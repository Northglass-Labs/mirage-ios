import CryptoKit
import Foundation
import Synchronization

/// A presentation may be in transit to the main actor when trust changes.
/// Revocation is synchronous. The notification releases already displayed media.
final class ViewingAccess: Sendable {
    static let revoked = Notification.Name("Mirage.ViewingAccess.revoked")
    private let valid = Mutex(true)
    var isValid: Bool { valid.withLock { $0 } }

    fileprivate func revoke() {
        valid.withLock { $0 = false }
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.revoked, object: nil)
        }
    }
}

/// Share one actor per namespace. Reopening a namespace runs crash recovery,
/// discarding staged files that have no committed reference.
actor Vault {
    typealias FileWriter = @Sendable (Data, URL, Data.WritingOptions) throws -> Void
    private let store: Store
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
         writeFile: @escaping FileWriter = { try $0.write(to: $1, options: $2) },
         replace: @escaping @Sendable (URL, URL) throws -> Void = Store.replace) throws {
        let name = namespace?.uuidString ?? "Mirage"
        store = Store(directory: URL.applicationSupportDirectory.appending(path: name),
                      deviceKey: DeviceKey(account: name), writeFile: writeFile, replaceSnapshot: replace)
        try store.recover()
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        try transaction { state, _ in try body(&state) }
    }

    func inspect<T: Sendable>(_ body: @Sendable (LocalState, isolated Vault) throws -> T) throws -> T {
        try body(store.load(store.key()), self)
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout LocalState, isolated Vault) throws -> T) throws -> T {
        let key = try store.key()
        var state = try store.load(key)
        let previous = state
        let result = try body(&state, self)
        state.renewViewingGrants(after: previous)
        // Close access before publication, even if the subsequent disk write fails.
        for (thread, token) in access where !state.preservesViewing(thread, from: previous) {
            token.revoke()
            access.removeValue(forKey: thread)
        }
        try store.commit(state, key: key)
        for id in previous.attachmentIDs.subtracting(state.attachmentIDs) {
            try? FileManager.default.removeItem(at: store.asset(id))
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
    let writeFile: Vault.FileWriter
    let replaceSnapshot: @Sendable (URL, URL) throws -> Void

    private var snapshot: URL { directory.appending(path: "snapshot") }

    func asset(_ id: UUID) -> URL { directory.appending(path: id.uuidString) }

    func key() throws -> SymmetricKey {
        guard let key = try deviceKey.load() else { throw CocoaError(.fileReadNoPermission) }
        return key
    }

    private func createOrResume() throws {
        let files = FileManager.default
        let staging = directory.appendingPathExtension("creating")
        let initial = Store(directory: staging, deviceKey: deviceKey, writeFile: writeFile,
                            replaceSnapshot: replaceSnapshot)
        // Publish in order: encrypted snapshot, Keychain item, directory rename.
        // Once a key exists, require its matching snapshot. Never replace either.
        if let key = try deviceKey.load() {
            _ = try initial.load(key)
        } else {
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            try files.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                      attributes: [.protectionKey: FileProtectionType.complete])
            try protect(staging)
            let key = SymmetricKey(size: .bits256)
            try initial.commit(LocalState(), key: key)
            try deviceKey.create(key)
        }
        try files.moveItem(at: staging, to: directory)
    }

    func recover() throws {
        let files = FileManager.default
        if !files.fileExists(atPath: directory.path) { try createOrResume() }

        let state = try load(key())
        let retained = Set(state.attachmentIDs.map(\.uuidString)).union([snapshot.lastPathComponent])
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

    func commit(_ state: LocalState, key: SymmetricKey) throws {
        for id in state.attachmentIDs {
            guard FileManager.default.isReadableFile(atPath: asset(id).path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        let bytes = try PropertyListEncoder().encode(state)
        guard let combined = try AES.GCM.seal(bytes, using: key).combined else {
            throw CocoaError(.fileWriteUnknown)
        }
        try write(combined) { try replaceSnapshot($0, snapshot) }
    }

    private func protect(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        try target.setResourceValues(values)
    }

    func write(_ data: Data, publish: (URL) throws -> Void) throws {
        let temporary = directory.appending(path: ".pending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try writeFile(data, temporary, [.withoutOverwriting, .completeFileProtection])
        try protect(temporary)
        let file = try FileHandle(forWritingTo: temporary)
        try file.synchronize()
        try file.close()
        try publish(temporary)
    }

    // Same directory, same volume. Publish the prepared inode with its own protection metadata.
    static func replace(_ temporary: URL, _ destination: URL) throws {
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
