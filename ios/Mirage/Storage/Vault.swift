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
         videoCapacity: @escaping VideoFiles.Capacity = VideoFiles.capacity,
         writeFile: @escaping FileWriter = { try $0.write(to: $1, options: $2) },
         replace: @escaping @Sendable (URL, URL) throws -> Void = Store.replace) throws {
        let name = namespace?.uuidString ?? "Mirage"
        store = Store(directory: URL.applicationSupportDirectory.appending(path: name),
                      deviceKey: DeviceKey(account: name), videoCapacity: videoCapacity,
                      writeFile: writeFile, replaceSnapshot: replace)
        try store.recover()
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        try transaction { state, _ in try body(&state) }
    }

    func inspect<T: Sendable>(_ body: @Sendable (LocalState, isolated Vault) throws -> T) throws -> T {
        try body(store.load(store.key()), self)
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
        let key = try store.key()
        var state = try store.load(key)
        let previous = state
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
        if let video {
            try videoFiles.publish(video)
            published = true
        }
        try store.commit(state, key: key, checkingSpace: published)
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
        _ = try store.key()
        try store.write(ciphertext) { temporary in
            try FileManager.default.moveItem(at: temporary, to: store.asset(id))
        }
    }

    func read(_ id: UUID) throws -> Data {
        _ = try store.key()
        return try Data(contentsOf: store.asset(id))
    }
}

private extension LocalState {
    func preservesViewing(_ thread: ConversationID, from previous: LocalState) -> Bool {
        guard let owner = try? enrolled().card, owner == previous.account?.card else { return false }
        func changed(_ peer: UUID) -> Bool {
            let before = previous.contacts[peer], after = contacts[peer]
            return before?.card != after?.card || before?.changed != after?.changed ||
                before?.suspensionGeneration != after?.suspensionGeneration || before?.canSend != after?.canSend
        }
        switch thread {
        case .direct(let peer):
            return previous.contacts[peer]?.card == contacts[peer]?.card && canMessage(peer, in: thread)
        case .group(let id):
            guard let old = previous.groups[id], let group = groups[id],
                  old.active == group.active, old.roster.id == group.roster.id,
                  old.roster.revision == group.roster.revision, old.roster.members == group.roster.members,
                  old.proofs == group.proofs else { return false }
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

private struct Store: Sendable {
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

    private func createOrResume() throws {
        let files = FileManager.default
        let staging = directory.appendingPathExtension("creating")
        let initial = Store(directory: staging, deviceKey: deviceKey, videoCapacity: videoCapacity, writeFile: writeFile,
                            replaceSnapshot: replaceSnapshot)
        // Publish in order: encrypted snapshot, Keychain item, directory rename.
        // Once a key exists, require its matching snapshot. Never replace either.
        if let key = try deviceKey.load() {
            _ = try initial.load(key)
        } else {
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            try files.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ProtectedFiles.create(staging)
            let key = SymmetricKey(size: .bits256)
            try initial.commit(LocalState(), key: key)
            try deviceKey.create(key)
        }
        try files.moveItem(at: staging, to: directory)
    }

    func recover() throws {
        let files = FileManager.default
        if !files.fileExists(atPath: directory.path) { try createOrResume() }

        let hasVideos = files.fileExists(atPath: videoFiles.root.path)
        if hasVideos { try videoFiles.prepare(sweepingScratch: true) }
        var state = try load(key())
        // If this can't be stored, the notice goes out when its save has taken too long.
        if state.releaseSaves() { try? commit(state, key: key()) }
        if hasVideos { try videoFiles.recover(state) }
        let retained = Set(state.attachmentIDs.map(\.uuidString))
            .union([snapshot.lastPathComponent, videoFiles.root.lastPathComponent])
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where !retained.contains(file.lastPathComponent) {
            try files.removeItem(at: file)
        }
    }

    func load(_ key: SymmetricKey) throws -> LocalState {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: snapshot))
        let bytes = try AES.GCM.open(box, using: key)
        return try PropertyListDecoder().decode(LocalState.self, from: bytes)
    }

    func commit(_ state: LocalState, key: SymmetricKey, checkingSpace: Bool = false) throws {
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
        try write(combined) { try replaceSnapshot($0, snapshot) }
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
