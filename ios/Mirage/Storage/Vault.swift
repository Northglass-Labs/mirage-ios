import CryptoKit
import Foundation
import Synchronization

/// A presentation may be in transit to the main actor when trust changes.
/// Notify on the revoking thread so buffered audio is silent before publication.
final class ViewingAccess: Sendable {
    static let revoked = Notification.Name("Mirage.ViewingAccess.revoked")
    private let valid = Mutex(true)
    var isValid: Bool { valid.withLock { $0 } }

    fileprivate func revoke() {
        valid.withLock { $0 = false }
        NotificationCenter.default.post(name: Self.revoked, object: self)
    }
}

/// Share one actor per namespace. Reopening a namespace runs crash recovery,
/// discarding staged files that have no committed reference.
actor Vault {
    typealias FileWriter = @Sendable (Data, URL, Data.WritingOptions) throws -> Void
    private let store: Store
    /// Keep photo-only vaults unchanged until a caller first needs video storage.
    nonisolated var videoFiles: VideoFiles {
        get throws {
            let files = store.videoFiles
            try files.prepare()
            return files
        }
    }
    private var access: [ConversationID: ViewingAccess] = [:]
    /// The state that the file holds, as the key opened or wrote it last. Reading it again is slow.
    private struct Opened: Sendable {
        let state: LocalState
        let key: SHA256.Digest
        let version: SnapshotVersion
    }
    /// Outside the actor, so that it's gone at once when the app leaves, whatever the vault is doing.
    private let memory = Mutex<(active: Bool, opened: Opened?)>((true, nil))

    /// The iPhone can lock at any time once the app is in the background, and nothing may run then to forget
    /// what the key opened. So nothing is kept there, and every call opens the file for itself.
    nonisolated func setActive(_ active: Bool) {
        memory.withLock { $0 = (active, active ? $0.opened : nil) }
    }

    nonisolated var isOpened: Bool { memory.withLock { $0.opened != nil } }

    /// Grows with everything that is stored here, by any vault in this process.
    nonisolated var writes: Int { store.written }

    func viewingAccess(for peer: UUID) -> ViewingAccess {
        viewingAccess(for: .direct(peer))
    }

    func viewingAccess(for thread: ConversationID) -> ViewingAccess {
        if let existing = access[thread] { return existing }
        let token = ViewingAccess()
        access[thread] = token
        return token
    }

    init(namespace: UUID? = nil,
         deviceKey: DeviceKey? = nil,
         videoCapacity: @escaping VideoFiles.Capacity = VideoFiles.capacity,
         writeFile: @escaping FileWriter = { try $0.write(to: $1, options: $2) },
         replace: @escaping @Sendable (URL, URL) throws -> Void = Store.replace) throws {
        let name = namespace?.uuidString ?? "Mirage"
        store = Store(directory: URL.applicationSupportDirectory.appending(path: name),
                      deviceKey: deviceKey ?? DeviceKey(account: name), videoCapacity: videoCapacity,
                      writeFile: writeFile, replaceSnapshot: replace)
        try store.recover()
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        try transaction { state, _ in try body(&state) }
    }

    func inspect<T: Sendable>(_ body: @Sendable (LocalState, isolated Vault) throws -> T) throws -> T {
        try body(open().1, self)
    }

    /// The Keychain is asked every time. Without the key, nothing that it opened is left.
    private func key() throws -> SymmetricKey {
        do { return try store.key() } catch {
            memory.withLock { $0.opened = nil }
            throw error
        }
    }

    private func open() throws -> (SymmetricKey, LocalState) {
        // The version comes before the file is read. If another vault writes it meanwhile, the next call reads it again.
        let key = try key(), version = store.version
        if let opened = memory.withLock({ $0.opened }), opened.key == key.digest, opened.version == version {
            return (key, opened.state)
        }
        memory.withLock { $0.opened = nil }
        let state = try store.load(key)
        keep(state, key: key, version: version)
        return (key, state)
    }

    private func keep(_ state: LocalState, key: SymmetricKey, version: SnapshotVersion?) {
        let opened = version.map { Opened(state: state, key: key.digest, version: $0) }
        memory.withLock { $0.opened = $0.active ? opened : nil }
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout LocalState, isolated Vault) throws -> T) throws -> T {
        try transact(publishing: nil) { state, vault in (try body(&state, vault), nil) }
    }

    /// Take ownership of a newly sealed outgoing asset, even if opening the vault fails.
    func transaction<T: Sendable>(publishingVideo video: SealedVideo,
                                  _ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        try transact(publishing: video.assetID) { state, _ in (try body(&state), video) }
    }

    /// The key comes from the descriptor stored when the packet arrived. Keep the
    /// resumable download on failure, even if its snapshot cannot be read.
    func transaction<T: Sendable>(promotingDownload id: UUID,
                                  _ body: @Sendable (inout LocalState) throws -> (T, SealedVideo)) throws -> T {
        try transact(publishing: id, fromDownload: true) { state, _ in try body(&state) }
    }

    private func transact<T: Sendable>(publishing id: UUID?, fromDownload: Bool = false,
        _ body: @Sendable (inout LocalState, isolated Vault) throws -> (T, SealedVideo?)) throws -> T {
        let videoFiles = store.videoFiles
        var rollbackID = id
        var published = false
        defer {
            if let id = rollbackID {
                let staged = videoFiles.staging.appending(path: id.uuidString)
                let final = videoFiles.committed.appending(path: id.uuidString)
                if !fromDownload {
                    try? FileManager.default.removeItem(at: published ? final : staged)
                } else if published {
                    try? FileManager.default.moveItem(at: final, to: staged)
                }
            }
        }
        let (key, previous) = try open()
        var state = previous
        if let id {
            let registered = previous.videoDownloads[id] != nil
            guard registered == fromDownload else {
                // This caller does not own the staged files.
                rollbackID = nil
                throw VideoParts.Failure.invalidPart
            }
        }
        let (result, video) = try body(&state, self)
        // Only authenticated publication can introduce a committed asset.
        for (asset, manifest) in state.videoAssets where previous.videoAssets[asset] != manifest {
            throw VideoParts.Failure.invalidPart
        }
        for (asset, manifest) in state.videoDownloads {
            guard previous.videoAssets[asset] == nil else { throw VideoParts.Failure.invalidPart }
            if let old = previous.videoDownloads[asset] {
                guard old == manifest else { throw VideoParts.Failure.invalidPart }
            } else {
                try manifest.validate()
            }
        }
        if let id, let video {
            guard video.assetID == id, previous.videoAssets[id] == nil,
                  previous.videoDownloads[id].map({ $0 == video.manifest }) ?? true
            else { throw VideoParts.Failure.invalidPart }
            state.videoDownloads[id] = nil
            state.videoAssets[id] = video.manifest
        }
        state.renewViewingGrants(after: previous)
        // Close access before publication, even if the subsequent disk write fails.
        for (thread, token) in access where !state.preservesViewing(thread, from: previous) {
            token.revoke()
            access.removeValue(forKey: thread)
        }
        // Every refresh looks for what has expired, and mostly finds nothing. A new video always changes the state.
        guard state != previous else { return result }
        if let video {
            try videoFiles.publish(video)
            published = true
        }
        let version = try store.commit(state, key: key, checkingSpace: published)
        keep(state, key: key, version: version)
        rollbackID = nil
        for id in previous.attachmentIDs.subtracting(state.attachmentIDs) {
            try? FileManager.default.removeItem(at: store.asset(id))
        }
        for id in previous.videoAssets.keys where state.videoAssets[id] == nil {
            try? FileManager.default.removeItem(at: videoFiles.committed.appending(path: id.uuidString))
        }
        for id in previous.videoDownloads.keys where state.videoDownloads[id] == nil {
            try? FileManager.default.removeItem(at: videoFiles.staging.appending(path: id.uuidString))
        }
        return result
    }

    /// Recovery handles process termination. An ordinary failure frees just this staged file.
    func transaction<T: Sendable>(staging bytes: Data?, id: UUID,
                                  _ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        guard let bytes else { return try transaction(body) }
        try stage(bytes, id: id)
        var retained = false
        defer {
            if !retained { try? FileManager.default.removeItem(at: store.asset(id)) }
        }
        let (result, referenced) = try transaction { state in
            let result = try body(&state)
            return (result, state.attachmentIDs.contains(id))
        }
        retained = referenced
        return result
    }

    func stage(_ ciphertext: Data, id: UUID) throws {
        _ = try key()
        try store.write(ciphertext) { temporary in
            try FileManager.default.moveItem(at: temporary, to: store.asset(id))
        }
    }

    func read(_ id: UUID) throws -> Data {
        _ = try key()
        return try Data(contentsOf: store.asset(id))
    }
}

private extension LocalState {
    func preservesViewing(_ thread: ConversationID, from previous: LocalState) -> Bool {
        guard let owner = try? enrolled().card, owner == previous.account?.card else { return false }
        func changed(_ peer: UUID) -> Bool {
            let before = previous.contacts[peer], after = contacts[peer]
            return before?.card != after?.card || before?.changed != after?.changed ||
                before?.suspensionGeneration != after?.suspensionGeneration
        }
        switch thread {
        case .direct(let peer):
            return previous.contacts[peer]?.card == contacts[peer]?.card && canMessage(peer, in: thread)
        case .group(let id):
            guard let old = previous.groups[id], let group = groups[id],
                  old.active == group.active, old.roster.id == group.roster.id,
                  old.roster.revision == group.roster.revision, old.roster.members == group.roster.members else { return false }
            // A departed author can still have an open saved copy, long after
            // their short-lived delivery roster has been pruned.
            for peer in previous.contacts.keys where changed(peer) {
                if group.roster.member(peer) != nil || previous.history.values.contains(where: {
                    $0.conversation == thread && $0.author == peer
                }) { return false }
            }
            return true
        }
    }
}

private extension SymmetricKey {
    var digest: SHA256.Digest { withUnsafeBytes { SHA256.hash(data: $0) } }
}

/// Tells one write of the snapshot from the next. A file can keep its size and its time, so this process counts too.
private struct SnapshotVersion: Equatable, Sendable {
    private let device: dev_t, file: ino_t, size: off_t, seconds: Int, nanoseconds: Int
    var writes: Int

    init?(_ url: URL, writes: Int = 0) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        (device, file, size) = (info.st_dev, info.st_ino, info.st_size)
        (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        self.writes = writes
    }
}

private struct Store: Sendable {
    /// By folder, by any vault in this process.
    private static let writes = Mutex<[String: Int]>([:])

    let directory: URL
    let deviceKey: DeviceKey
    let videoCapacity: VideoFiles.Capacity
    let writeFile: Vault.FileWriter
    let replaceSnapshot: @Sendable (URL, URL) throws -> Void

    private var snapshot: URL { directory.appending(path: "snapshot") }
    var videoFiles: VideoFiles {
        VideoFiles(root: directory.appending(path: "videos"), availableCapacity: videoCapacity)
    }

    func asset(_ id: UUID) -> URL { directory.appending(path: id.uuidString) }

    func key() throws -> SymmetricKey {
        guard let key = try deviceKey.load() else { throw CocoaError(.fileReadNoPermission) }
        return key
    }

    private var staged: Store {
        Store(directory: directory.appendingPathExtension("creating"), deviceKey: deviceKey, videoCapacity: videoCapacity,
              writeFile: writeFile, replaceSnapshot: replaceSnapshot)
    }

    private var exists: Bool {
        get throws {
            // A folder that can't be looked at isn't a missing one.
            do {
                _ = try FileManager.default.attributesOfItem(atPath: directory.path)
                return true
            } catch CocoaError.fileReadNoSuchFile { return false }
        }
    }

    /// False if this key never opens what is here. Throws if it can't be read now, or if a newer build wrote it.
    private func opens(with key: SymmetricKey) throws -> Bool {
        do {
            _ = try load(key)
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch is CryptoKitError {
            return false
        }
    }

    /// Seal an empty state, then store its key. The caller publishes the folder last.
    private func create() throws {
        let files = FileManager.default
        if try exists { try files.removeItem(at: directory) }
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ProtectedFiles.create(directory)
        let key = SymmetricKey(size: .bits256)
        try commit(LocalState(), key: key)
        try deviceKey.create(key)
    }

    /// The Keychain outlives the app's files when the app is deleted, and the files outlive their key when the
    /// passcode is removed. Anything that could still be opened stays:
    /// - Key and folder: open it. If that fails it stays as it is, except beside a staged folder that this key
    ///   does open. Then the folder is from a lost key, and its replacement was interrupted.
    /// - Key, no folder: publish the staged one, which an interrupted launch left. If this key doesn't open one,
    ///   the app was deleted. A staged folder has only an empty state, so nothing is lost with it.
    /// - No key: start fresh. A folder that is there can never be opened. It goes only once the Keychain has
    ///   taken a new key, which it refuses while there is an old one.
    private func prepare() throws {
        let files = FileManager.default, staged = staged, found = try exists
        if let key = try deviceKey.load() {
            if found {
                guard try staged.exists else { return }
                guard try !opens(with: key) else {
                    // Nothing depends on it, and the next launch tries again.
                    try? files.removeItem(at: staged.directory)
                    return
                }
                guard try staged.opens(with: key) else { return }
            } else if try !staged.opens(with: key) {
                try deviceKey.delete()
                try staged.create()
            }
        } else {
            try staged.create()
        }
        if found { try files.removeItem(at: directory) }
        try files.moveItem(at: staged.directory, to: directory)
    }

    func recover() throws {
        try prepare()
        let files = FileManager.default
        let hasVideos = files.fileExists(atPath: videoFiles.root.path)
        if hasVideos { try videoFiles.prepare(sweepingScratch: true) }
        var state = try load(key())
        // If this can't be stored, the notice goes out when its save has taken too long.
        if state.releaseSaves() { _ = try? commit(state, key: key()) }
        if hasVideos { try videoFiles.recover(state) }
        let retained = Set(state.attachmentIDs.map(\.uuidString))
            .union([snapshot.lastPathComponent, videoFiles.root.lastPathComponent])
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where !retained.contains(file.lastPathComponent) {
            try files.removeItem(at: file)
        }
    }

    var written: Int { Self.writes.withLock { $0[directory.path, default: 0] } }

    var version: SnapshotVersion? { SnapshotVersion(snapshot, writes: written) }

    func load(_ key: SymmetricKey) throws -> LocalState {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: snapshot))
        let bytes = try AES.GCM.open(box, using: key)
        return try PropertyListDecoder().decode(LocalState.self, from: bytes)
    }

    /// Returns the version of the file that has this state now.
    @discardableResult
    func commit(_ state: LocalState, key: SymmetricKey, checkingSpace: Bool = false) throws -> SnapshotVersion? {
        for id in state.attachmentIDs {
            guard FileManager.default.isReadableFile(atPath: asset(id).path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        let bytes = try PropertyListEncoder().encode(state)
        guard let combined = try AES.GCM.seal(bytes, using: key).combined else {
            throw CocoaError(.fileWriteUnknown)
        }
        if checkingSpace { try videoFiles.requireSpace(combined.count) }
        var version: SnapshotVersion?
        try write(combined) { temporary in
            // Moving it changes none of this. If another vault replaces it at once, this is not the version of that one.
            version = SnapshotVersion(temporary)
            defer {
                version?.writes = Self.writes.withLock {
                    $0[directory.path, default: 0] += 1
                    return $0[directory.path, default: 0]
                }
            }
            try replaceSnapshot(temporary, snapshot)
        }
        return version
    }

    func write(_ data: Data, publish: (URL) throws -> Void) throws {
        try ProtectedFiles.write(data, in: directory, using: writeFile, publish: publish)
    }

    // Same directory, same volume. Publish the prepared inode with its own protection metadata.
    static func replace(_ temporary: URL, _ destination: URL) throws {
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
