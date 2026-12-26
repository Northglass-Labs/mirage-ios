import Foundation

struct VideoFiles: Sendable {
    typealias Capacity = @Sendable (URL) throws -> Int64
    let root: URL
    /// Clear files, so not always beside the sealed ones.
    let scratch: URL
    let availableCapacity: Capacity
    var staging: URL { root.appending(path: "staging") }
    var committed: URL { root.appending(path: "committed") }
    /// Links to the parts of limited videos that are being viewed. The parts are sealed, so they stay in the store:
    /// `scratch` can be in another container, and iOS may not allow a link from one into the other.
    var viewing: URL { root.appending(path: "viewing") }

    init(root: URL, scratch: URL? = nil, availableCapacity: @escaping Capacity) {
        self.root = root
        self.scratch = scratch ?? root.appending(path: "scratch")
        self.availableCapacity = availableCapacity
    }

    static func capacity(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let bytes = values.volumeAvailableCapacityForImportantUsage else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        return bytes
    }

    func requireSpace(_ bytes: Int) throws {
        guard bytes > 0, try availableCapacity(root) >= bytes else { throw CocoaError(.fileWriteOutOfSpace) }
    }

    /// Check headroom for the draft and its encrypted copy before starting capture.
    func newRecording(reserving bytes: Int) throws -> URL {
        try ProtectedFiles.requireDirectory(root)
        try ProtectedFiles.requireDirectory(scratch)
        try requireSpace(bytes)
        return scratch.appending(path: UUID().uuidString + ".mp4")
    }

    /// Seals a file from scratch storage. The caller still owns the clear file.
    func sealRecording(file: URL, id: UUID) throws -> SealedVideo {
        try ProtectedFiles.requireDirectory(root)
        try ProtectedFiles.requireDirectory(scratch)
        let files = FileManager.default
        guard file.isFileURL, file.deletingLastPathComponent().path == scratch.path,
              file.pathExtension == "mp4", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
              try files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular
        else { throw CocoaError(.fileReadNoPermission) }
        return try VideoParts.seal(file: file, in: staging, id: id)
    }

    /// Writes a committed video in the clear to a file from `newRecording`. The caller owns that file, also if this fails.
    /// `wrote` hears after each part how many bytes are there.
    func unseal(_ video: SealedVideo, to clear: URL, wrote: (Int64) throws -> Void = { _ in }) throws {
        let size = try Int64(video.manifest.validate())
        try ProtectedFiles.write(Data(), to: clear)
        let file = try FileHandle(forWritingTo: clear)
        defer { try? file.close() }
        for start in stride(from: 0, to: size, by: VideoManifest.clearPartSize) {
            let end = min(size, start + Int64(VideoManifest.clearPartSize))
            try autoreleasepool { try file.write(contentsOf: VideoParts.read(start..<end, from: video, in: committed)) }
            try wrote(end)
        }
    }

    func stage(_ bytes: Data, index: Int, for manifest: VideoManifest, assetID: UUID) throws {
        try manifest.validate()
        guard manifest.parts.indices.contains(index) else { throw VideoParts.Failure.invalidPart }
        let part = manifest.parts[index]
        try VideoParts.validate(bytes, for: part)
        try requireSpace(bytes.count)
        let directory = staging.appending(path: assetID.uuidString)
        try ProtectedFiles.prepareDirectory(directory)
        try ProtectedFiles.write(bytes, to: directory.appending(path: "\(index).part"))
    }

    func publish(_ video: SealedVideo) throws {
        let name = video.assetID.uuidString
        let source = staging.appending(path: name)
        try ProtectedFiles.requireDirectory(source)
        try VideoParts.authenticate(video, in: staging)
        let files = FileManager.default
        let expected = Set(video.manifest.parts.indices.map { "\($0).part" })
        guard Set(try files.contentsOfDirectory(atPath: source.path)) == expected else {
            throw VideoParts.Failure.invalidPart
        }
        try files.moveItem(at: source, to: committed.appending(path: name))
    }

    /// `sweeping` removes what was only there while it was used.
    func prepare(sweeping: Bool = false) throws {
        for directory in [root, staging, committed, viewing] {
            try ProtectedFiles.prepareDirectory(directory)
        }
        try FileManager.default.createDirectory(at: scratch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ProtectedFiles.prepareDirectory(scratch)
        guard sweeping else { return }
        let files = FileManager.default
        for folder in [scratch, viewing] {
            for item in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try files.removeItem(at: item)
            }
        }
    }

    func recover(_ state: LocalState) throws {
        let files = FileManager.default
        // A crash after the move but before the commit leaves a download in committed.
        for id in state.videoDownloads.keys {
            let published = committed.appending(path: id.uuidString)
            let partial = staging.appending(path: id.uuidString)
            if files.fileExists(atPath: published.path), !files.fileExists(atPath: partial.path) {
                try files.moveItem(at: published, to: partial)
            }
        }
        for (directory, references) in [(committed, state.videoAssets), (staging, state.videoDownloads)] {
            for asset in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                guard let id = UUID(uuidString: asset.lastPathComponent), let manifest = references[id] else {
                    try files.removeItem(at: asset)
                    continue
                }
                try ProtectedFiles.requireDirectory(asset)
                let expected = Set(manifest.parts.indices.map { "\($0).part" })
                for part in try files.contentsOfDirectory(at: asset, includingPropertiesForKeys: nil)
                    where !expected.contains(part.lastPathComponent) {
                    try files.removeItem(at: part)
                }
            }
        }
    }
}

enum ProtectedFiles {
    /// As in Signal: the extension stores what arrives while the iPhone is locked.
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    static func prepareDirectory(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try create(url)
                return
            } catch CocoaError.fileWriteFileExists {
                // Capture and transfer can initialize the same directory concurrently.
            }
        }
        try requireDirectory(url)
        try protect(url)
    }

    static func requireDirectory(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    static func protect(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        try target.setResourceValues(values)
    }

    static func create(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: protection])
        do {
            try protect(directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func write(_ data: Data, to url: URL) throws {
        try write(data, in: url.deletingLastPathComponent(), using: { try $0.write(to: $1, options: $2) }) {
            try FileManager.default.moveItem(at: $0, to: url)
        }
    }

    static func write(_ data: Data, in directory: URL, using writer: Vault.FileWriter,
                      publish: (URL) throws -> Void) throws {
        let temporary = directory.appending(path: ".pending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try writer(data, temporary, [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        try protect(temporary)
        try sync(temporary)
        try publish(temporary)
    }

    /// Returns once the file is on the disk.
    static func sync(_ file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.synchronize()
        try handle.close()
    }

    /// Returns once the names in this folder are on the disk, such as one that something was given there by a move.
    static func sync(folder: URL) throws {
        // A `FileHandle` opens no folder.
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

extension FileManager {
    /// Throws if it can't be looked at now. That isn't the same as missing.
    func has(_ url: URL) throws -> Bool {
        do {
            _ = try attributesOfItem(atPath: url.path)
            return true
        } catch CocoaError.fileReadNoSuchFile { return false }
    }
}
