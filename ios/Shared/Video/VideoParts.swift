import CryptoKit
import Foundation

/// The key belongs only in a private descriptor. Local references use the asset ID and manifest.
struct SealedVideo: Sendable {
    let manifest: VideoManifest
    let key: Data
    let assetID: UUID
}

enum VideoParts {
    enum Failure: Error { case invalidSize, invalidPart, invalidRange }

    static let maximumClearSize = VideoManifest.maximumParts * VideoManifest.clearPartSize

    /// Caller owns the source. For camera drafts use VideoFiles.sealRecording, which checks where the file is.
    static func seal(file: URL, in root: URL, id: UUID) throws -> SealedVideo {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        guard size > 0, size <= UInt64(maximumClearSize) else { throw Failure.invalidSize }
        try input.seek(toOffset: 0)
        let sealed = try seal(total: Int(size), in: root, id: id) { try input.read(upToCount: $0.count) }
        guard try input.seekToEnd() == size else {
            try? FileManager.default.removeItem(at: root.appending(path: sealed.assetID.uuidString))
            throw Failure.invalidSize
        }
        return sealed
    }

    /// The clear bytes stay in memory.
    static func seal(_ bytes: Data, in root: URL, id: UUID) throws -> SealedVideo {
        guard !bytes.isEmpty, bytes.count <= maximumClearSize else { throw Failure.invalidSize }
        return try seal(total: bytes.count, in: root, id: id) {
            bytes.dropFirst($0.lowerBound).prefix($0.count)
        }
    }

    /// Asks for one part after the other.
    private static func seal(total: Int, in root: URL, id: UUID, read: (Range<Int>) throws -> Data?) throws -> SealedVideo {
        let stride = VideoManifest.clearPartSize
        let count = (total + stride - 1) / stride
        let key = SymmetricKey(size: .bits256)
        let assetID = UUID()
        let directory = root.appending(path: assetID.uuidString)
        try ProtectedFiles.create(directory)
        var complete = false
        defer {
            if !complete { try? FileManager.default.removeItem(at: directory) }
        }
        var parts: [VideoManifest.Part] = []
        for index in 0..<count {
            try Task.checkCancellation()
            try autoreleasepool {
                let start = index * stride, length = min(stride, total - start)
                guard let data = try read(start..<(start + length)), data.count == length else {
                    throw Failure.invalidSize
                }
                let aad = header(id, index: index, count: count, total: total)
                guard let bytes = try AES.GCM.seal(data, using: key, authenticating: aad).combined else {
                    throw Failure.invalidPart
                }
                try ProtectedFiles.write(bytes, to: directory.appending(path: "\(index).part"))
                parts.append(.init(index: index, size: bytes.count, digest: Data(SHA256.hash(data: bytes))))
            }
        }
        let manifest = VideoManifest(attachmentID: id, parts: parts)
        try manifest.validate()
        complete = true
        return SealedVideo(manifest: manifest, key: key.withUnsafeBytes { Data($0) }, assetID: assetID)
    }

    static func read(_ range: Range<Int64>, from video: SealedVideo, in root: URL) throws -> Data {
        let total = try video.manifest.validate()
        guard video.key.count == 32, range.lowerBound >= 0, range.upperBound <= Int64(total),
              range.upperBound - range.lowerBound <= Int64(VideoManifest.partSize) else {
            throw Failure.invalidRange
        }
        var result = Data(capacity: range.count)
        var offset = Int(range.lowerBound)
        while offset < range.upperBound {
            try Task.checkCancellation()
            try autoreleasepool {
                let index = offset / VideoManifest.clearPartSize
                let bytes = try open(index, from: video, in: root, total: total)
                let start = offset % VideoManifest.clearPartSize
                let length = min(bytes.count - start, Int(range.upperBound) - offset)
                result.append(bytes[start..<(start + length)])
                offset += length
            }
        }
        return result
    }

    /// All of it at once. Only for something as small as a photo.
    static func read(_ video: SealedVideo, in root: URL, limit: Int) throws -> Data {
        let total = try video.manifest.validate()
        guard total <= limit else { throw Failure.invalidSize }
        var bytes = Data(capacity: total)
        for start in stride(from: 0, to: total, by: VideoManifest.clearPartSize) {
            bytes += try read(Int64(start)..<Int64(min(total, start + VideoManifest.clearPartSize)), from: video, in: root)
        }
        return bytes
    }

    /// A receiver must authenticate every part before the video joins the chat. The Signal
    /// session was saved when the packet arrived.
    static func authenticate(_ video: SealedVideo, in root: URL) throws {
        let total = try video.manifest.validate()
        guard video.key.count == 32 else { throw Failure.invalidPart }
        for index in video.manifest.parts.indices {
            try Task.checkCancellation()
            try autoreleasepool {
                _ = try open(index, from: video, in: root, total: total)
            }
        }
    }

    /// A part is exactly the one that the sender's message lists, and still doesn't open with the key in it.
    /// Downloading it again would only bring the same bytes. A part that is damaged or can't be read now
    /// says nothing about that.
    static func canNeverOpen(_ video: SealedVideo, in root: URL) -> Bool {
        guard let total = try? video.manifest.validate() else { return false }
        return video.manifest.parts.indices.contains { index in
            autoreleasepool {
                guard let bytes = try? ciphertext(video.manifest.parts[index], assetID: video.assetID, in: root)
                else { return false }
                return (try? decrypt(bytes, index: index, of: video, total: total)) == nil
            }
        }
    }

    /// Upload retries need only the ciphertext reference.
    static func ciphertext(_ part: VideoManifest.Part, assetID: UUID, in root: URL) throws -> Data {
        guard (0..<VideoManifest.maximumParts).contains(part.index),
              part.size > VideoManifest.overhead, part.size <= VideoManifest.partSize else {
            throw Failure.invalidPart
        }
        let file = root.appending(path: assetID.uuidString).appending(path: "\(part.index).part")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: part.size + 1) else { throw Failure.invalidPart }
        try validate(bytes, for: part)
        return bytes
    }

    static func validate(_ bytes: Data, for part: VideoManifest.Part) throws {
        guard bytes.count == part.size, Data(SHA256.hash(data: bytes)) == part.digest else {
            throw Failure.invalidPart
        }
    }

    private static func open(_ index: Int, from video: SealedVideo, in root: URL, total: Int) throws -> Data {
        let bytes = try ciphertext(video.manifest.parts[index], assetID: video.assetID, in: root)
        return try decrypt(bytes, index: index, of: video, total: total)
    }

    private static func decrypt(_ bytes: Data, index: Int, of video: SealedVideo, total: Int) throws -> Data {
        let manifest = video.manifest
        let aad = header(manifest.attachmentID, index: index, count: manifest.parts.count, total: total)
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: SymmetricKey(data: video.key),
                                    authenticating: aad)
        } catch { throw Failure.invalidPart }
    }

    private static func header(_ id: UUID, index: Int, count: Int, total: Int) -> Data {
        var aad = Data("MirageVideo".utf8)
        aad.append(1)
        withUnsafeBytes(of: id.uuid) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(index).bigEndian) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(count).bigEndian) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(total).bigEndian) { aad.append(contentsOf: $0) }
        return aad
    }
}
