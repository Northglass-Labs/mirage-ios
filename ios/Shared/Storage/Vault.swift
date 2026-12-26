import CryptoKit
import Foundation
import SignalKit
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
    /// What the database holds, as it was read or written last. It stays while the vault does: decoding it is slow.
    private var opened: Store.Opened
    /// Both change if the store is replaced.
    private var database: CipherDatabase
    private var file: Store.FileIdentity
    private var cut: Task<Void, Never>?
    private let pauseBeforeCut: @Sendable () async throws -> Void
    private let signal: ProcessSignal
    private let resting = Mutex(false)
    /// Whoever called `changes()`.
    nonisolated let listeners = StoreListeners()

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

    /// Only the app `recovers`: it moves an older store here `first`, creates one where there is none, and removes what an
    /// interrupted launch or a failed delivery left. Without it, a store has to be there, and nothing around it changes.
    /// It has no default: an extension that forgot it would create an empty store before the app has moved the older one,
    /// and the app would then delete that as moved.
    init(location: StoreLocation,
         deviceKey: DeviceKey? = nil,
         recovers: Bool,
         first move: (DeviceKey) throws -> Void = { _ in },
         videoCapacity: @escaping VideoFiles.Capacity = VideoFiles.capacity,
         writeFile: @escaping FileWriter = { try $0.write(to: $1, options: $2) },
         pauseBeforeCut: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(750)) },
         beforeCommit: @escaping @Sendable () throws -> Void = {}) throws {
        self.pauseBeforeCut = pauseBeforeCut
        let key = deviceKey ?? DeviceKey(account: location.directory.lastPathComponent, group: location.keychainGroup)
        store = Store(directory: location.directory, scratch: location.scratch, deviceKey: key, videoCapacity: videoCapacity,
                      writeFile: writeFile, beforeCommit: beforeCommit)
        if recovers { try move(key) }
        (database, file, opened) = try recovers ? store.recover() : store.open()
        signal = ProcessSignal(name: location.directory.pathComponents.suffix(2).joined(separator: "/") + ".changed")
        signal.observe { [weak self] in
            Task { try? await self?.readElsewhere() }
        }
    }

    /// The app was left. Until it is back, nobody gets at the store through this vault: iOS ends an app that it suspends
    /// with a lock on the store, and what another process stores then is heard here too.
    nonisolated func rest() { resting.withLock { $0 = true } }
    nonisolated func wake() { resting.withLock { $0 = false } }

    /// For a process that has done its work and can be suspended at once. Whoever still has this vault gets nothing from
    /// it any more, and it holds no file and no lock. Cut the log before.
    func close() {
        rest()
        database.close()
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        try transaction { state, _ in try body(&state) }
    }

    func inspect<T: Sendable>(_ body: @Sendable (LocalState, isolated Vault) throws -> T) throws -> T {
        try checkStore()
        return try body(database.read { try current($0) }, self)
    }

    /// Reads again if another vault or process has committed. True if the state is another one since.
    @discardableResult func readElsewhere() throws -> Bool {
        let before = opened.state
        return try inspect { state, _ in state != before }
    }

    /// Every commit raises the counter. If another vault raised it, what is in memory is out of date.
    private func current(_ access: CipherDatabase.Access) throws -> LocalState {
        if try Store.counter(access) != opened.counter { take(try Store.load(access)) }
        return opened.state
    }

    /// What another vault stored can end a view here as well. Whatever read it, a transaction that fails later included,
    /// this is the one place that tells it.
    private func take(_ next: Store.Opened) {
        let previous = opened.state
        endViews(from: previous, to: next.state)
        opened = next
        listeners.tell(from: previous, to: next.state)
    }

    private func endViews(from previous: LocalState, to state: LocalState) {
        for (thread, token) in access where !state.preservesViewing(thread, from: previous) {
            token.revoke()
            access.removeValue(forKey: thread)
        }
    }

    /// Before every read and every commit. A file that was replaced or removed still works for whoever has it open, but
    /// what goes there is lost.
    private func checkStore() throws {
        guard !resting.withLock({ $0 }) else { throw CancellationError() }
        guard try store.identity() != file else { return }
        let next: Store.Opened
        (database, file, next) = try store.open()
        take(next)
    }

    /// Brings the store to rest, for the moment before the process gives up its background time: iOS ends an app that is
    /// suspended while it holds a lock on the store, and a cut takes them all. This vault cuts nothing after it, until it
    /// commits again. So call it last. True if the log is empty, and then nothing that was deleted is left in it. If
    /// not, because another process was reading, the caller can try again. `shrinking` also gives back the space of what
    /// was deleted: the extension opens no store that is too large.
    @discardableResult func cutLogNow(shrinking: Bool = false) async -> Bool {
        while let planned = cut {
            cut = nil
            planned.cancel()
            // It can have begun.
            await planned.value
        }
        return database.truncateLog(shrinking: shrinking)
    }

    /// Once nothing was written for a while. If another process is reading then, the next commit cuts at once.
    /// It holds the database and not the vault, so that the last burst's log goes too.
    private func cutLogSoon() {
        cut?.cancel()
        cut = Task.detached(priority: .utility) { [database, pauseBeforeCut, earlier = cut] in
            // If its time was over, that one cuts all the same. Whoever waits for this one waits for both.
            await earlier?.value
            guard (try? await pauseBeforeCut()) != nil, !Task.isCancelled else { return }
            database.truncateLog()
        }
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
    /// resumable download on failure, even if the vault cannot be read.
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
        try checkStore()
        // Another process may write the same store. Nobody does between reading the state here and the commit.
        let (result, previous, stored) = try database.write { access -> (T, LocalState, Store.Opened?) in
            let previous = try current(access)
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
            endViews(from: previous, to: state)
            // Every refresh looks for what has expired, and mostly finds nothing. A new video always changes the state.
            guard state != previous else { return (result, previous, nil) }
            if let video {
                try videoFiles.publish(video)
                published = true
            }
            return (result, previous, try store.commit(state, over: opened, in: access, checkingSpace: published))
        }
        guard let stored else { return result }
        guard try store.identity() == file else { throw CocoaError(.fileWriteUnknown) }
        opened = stored
        store.countWrite()
        rollbackID = nil
        let state = stored.state
        for id in previous.attachmentIDs.subtracting(state.attachmentIDs) {
            try? FileManager.default.removeItem(at: store.asset(id))
        }
        for id in previous.videoAssets.keys where state.videoAssets[id] == nil {
            try? FileManager.default.removeItem(at: videoFiles.committed.appending(path: id.uuidString))
        }
        for id in previous.videoDownloads.keys where state.videoDownloads[id] == nil {
            try? FileManager.default.removeItem(at: videoFiles.staging.appending(path: id.uuidString))
        }
        // A spent key goes at once, from the log too. So does what a cut that failed has left there: during a burst the
        // next try would be put off time and again.
        let cannotWait = database.owesCut || !previous.contentKeys.isSubset(of: state.contentKeys)
        if !cannotWait || !database.truncateLog() { cutLogSoon() }
        // Not before the cut: whoever hears this reads, and a reader is in its way.
        listeners.tell(from: previous, to: state)
        signal.post()
        return result
    }

    /// Recovery handles process termination. An ordinary failure frees just this staged file.
    func transaction<T: Sendable>(staging bytes: Data?, id: UUID,
                                  _ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        guard let bytes else { return try transaction(body) }
        try stage(bytes, id: id)
        return try transaction(owning: id, body)
    }

    /// A place in the store's folder for a file that is still arriving. It is there and empty, with the store's
    /// protection. No asset has such a name, so recovery or the next pass removes it if the process ends before it is
    /// one. Until then it belongs to whoever asked for it, who removes it in one place on every way out, also after a
    /// failed download and after `transaction(adopting:)`. Once that has taken it, nothing has this name any more.
    nonisolated func arrivingFile() throws -> URL {
        let file = store.directory.appending(path: Self.arriving + UUID().uuidString)
        try store.write(Data()) { try FileManager.default.moveItem(at: $0, to: file) }
        return file
    }

    private static let arriving = ".arriving-"

    /// Those of a pass whose process has ended. Only for whoever holds the relay lock: nobody else has one then.
    nonisolated func removeArrivingFiles() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        for name in names where name.hasPrefix(Self.arriving) {
            try? FileManager.default.removeItem(at: store.directory.appending(path: name))
        }
    }

    /// Takes the file as asset `id`. It is deleted unless the committed state refers to `id`.
    func transaction<T: Sendable>(adopting file: URL, id: UUID,
                                  _ body: @Sendable (inout LocalState) throws -> T) throws -> T {
        do {
            // Whoever filled it didn't wait for the disk, and a committed reference promises that it is there.
            try ProtectedFiles.sync(file)
            try FileManager.default.moveItem(at: file, to: store.asset(id))
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return try transaction(owning: id, body)
    }

    /// The file is in its place as asset `id`.
    private func transaction<T: Sendable>(owning id: UUID, _ body: @Sendable (inout LocalState) throws -> T) throws -> T {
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
        try store.write(ciphertext) { temporary in
            try FileManager.default.moveItem(at: temporary, to: store.asset(id))
        }
    }

    func read(_ id: UUID) throws -> Data { try Data(contentsOf: store.asset(id)) }
}

private extension LocalState {
    /// What opens each photo, video and story that is stored. A property that holds such a key belongs here, or the
    /// log keeps the key after it is spent.
    var contentKeys: Set<Data> {
        Set(inbox.map(\.snap.key) + videos.values.map(\.key) + stories.values.map(\.key)
            + videoInbox.values.compactMap { $0.descriptor?.key }
            + videoOutbox.values.flatMap { $0.copies.compactMap { $0.descriptor?.key } }
            + [keptShot?.key].compactMap(\.self))
    }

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

/// The state of Builds 1 to 14: one property list in a sealed file.
struct SealedSnapshot {
    let file: URL

    func load(_ key: SymmetricKey) throws -> LocalState {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        return try PropertyListDecoder().decode(LocalState.self, from: AES.GCM.open(box, using: key))
    }
}

/// The folder of a vault, and what is written there.
struct Store: Sendable {
    /// A state and the counter of the commit that stored it.
    struct Opened: Sendable {
        let state: LocalState
        let counter: Int64
    }

    /// Tells one database file from the next at the same place.
    struct FileIdentity: Equatable, Sendable {
        let device: dev_t, number: ino_t
    }

    private static let version: Int64 = 1
    /// Every table and index, by its name.
    private static let schema = StateRows.tables.filter { $0 != "history" }.map {
        (name: $0, sql: "CREATE TABLE IF NOT EXISTS \($0) (key TEXT PRIMARY KEY, value BLOB NOT NULL)")
    } + [
        (name: "history", sql: """
            CREATE TABLE IF NOT EXISTS history (key TEXT PRIMARY KEY, value BLOB NOT NULL,
                                                chat TEXT NOT NULL, position INTEGER NOT NULL, ends INTEGER)
            """),
        (name: "history_by_chat", sql: "CREATE INDEX IF NOT EXISTS history_by_chat ON history (chat, position)"),
        (name: "history_by_end", sql: "CREATE INDEX IF NOT EXISTS history_by_end ON history (ends)")
    ]
    /// By folder, by any vault in this process.
    private static let writes = Mutex<[String: Int]>([:])

    let directory: URL
    let scratch: URL
    let deviceKey: DeviceKey
    var videoCapacity: VideoFiles.Capacity = VideoFiles.capacity
    var writeFile: Vault.FileWriter = { try $0.write(to: $1, options: $2) }
    var beforeCommit: @Sendable () throws -> Void = {}

    private var file: URL { directory.appending(path: "store.sqlite") }
    var videoFiles: VideoFiles {
        VideoFiles(root: directory.appending(path: "videos"), scratch: scratch, availableCapacity: videoCapacity)
    }

    func asset(_ id: UUID) -> URL { directory.appending(path: id.uuidString) }

    private func key() throws -> SymmetricKey {
        guard let key = try deviceKey.load() else { throw CocoaError(.fileReadNoPermission) }
        return key
    }

    private var staged: Store {
        Store(directory: directory.appendingPathExtension("creating"), scratch: scratch, deviceKey: deviceKey,
              videoCapacity: videoCapacity, writeFile: writeFile, beforeCommit: beforeCommit)
    }

    /// False if this key never opens what is here. Throws if it can't be read now, or if a newer build wrote it.
    private func opens(with key: SymmetricKey) throws -> Bool {
        do {
            _ = try open(key)
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch CipherDatabase.Failure.unreadable {
            return false
        }
    }

    /// Prepare an empty database, then store its key. The caller publishes the folder last.
    private func create() throws {
        let key = DeviceKey.random()
        try build(LocalState(), under: key)
        try deviceKey.create(key)
    }

    /// Makes the folder with a database that holds this state. `media` puts the files there that it refers to, and syncs
    /// them. Nothing is left open, so that the folder can move, and it is on the disk by then.
    func build(_ state: LocalState, under key: SymmetricKey, media: (URL) throws -> Void = { _ in }) throws {
        let files = FileManager.default
        if try files.has(directory) { try files.removeItem(at: directory) }
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ProtectedFiles.create(directory)
        try media(directory)
        // SQLite fills the file that it finds, so its protection is there from the start. The log takes the folder's.
        try write(Data()) { try files.moveItem(at: $0, to: file) }
        let database = try connect(key)
        try database.write { access in
            try createTables(access)
            try access.run("CREATE TABLE meta (key TEXT PRIMARY KEY, value)")
            try access.run("INSERT INTO meta (key, value) VALUES ('counter', 0)")
            try access.run("PRAGMA user_version = \(Self.version)")
            _ = try commit(state, over: Opened(state: LocalState(), counter: 0), in: access)
        }
        guard try database.read(Self.load).state == state, database.truncateLog() else { throw CocoaError(.fileWriteUnknown) }
    }

    private func createTables(_ access: CipherDatabase.Access) throws {
        for (_, sql) in Self.schema { try access.run(sql) }
    }

    private func hasTables(_ access: CipherDatabase.Access) throws -> Bool {
        let found = try access.rows("SELECT name FROM sqlite_master").compactMap(\.first)
        return Self.schema.allSatisfy { found.contains(.text($0.name)) }
    }

    private func connect(_ key: SymmetricKey) throws -> CipherDatabase {
        try CipherDatabase(file: file, secret: key.withUnsafeBytes { Data($0) })
    }

    private func open(_ key: SymmetricKey) throws -> (CipherDatabase, FileIdentity) {
        // SQLite would create a missing one. If another file takes this one's place while it opens, the identity is the
        // old one's, and so the vault finds out.
        let file = try identity(), database = try connect(key)
        guard case .integer(let version)? = try database.read({ try $0.rows("PRAGMA user_version") }).first?.first, version > 0
        else { throw CipherDatabase.Failure.unreadable }
        // A newer build wrote it.
        guard version <= Self.version else { throw CocoaError(.fileReadUnknown) }
        // A table can be newer than the store. If none is missing, an opening doesn't wait for whoever writes now.
        if try !database.read(hasTables) { try database.write(createTables) }
        return (database, file)
    }

    func hasDatabase() throws -> Bool { try FileManager.default.has(file) }

    /// The file that has the database's name now. Throws if there is none.
    func identity() throws -> FileIdentity {
        var info = stat()
        guard stat(file.path, &info) == 0 else { throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown) }
        return FileIdentity(device: info.st_dev, number: info.st_ino)
    }

    /// The store that is here. Throws if there is none.
    func open() throws -> (CipherDatabase, FileIdentity, Opened) {
        // Before the first launch there is no key either.
        _ = try FileManager.default.attributesOfItem(atPath: file.path)
        let (database, file) = try open(key())
        return try (database, file, database.read(Self.load))
    }

    /// The Keychain outlives the app's files when the app is deleted. Anything that could still be opened stays:
    /// - Key and folder: open it. If that fails it stays as it is, except beside a staged folder that this key
    ///   does open. Then the folder is from a lost key, and its replacement was interrupted.
    /// - Key, no folder: publish the staged one, which an interrupted launch left. If this key doesn't open one,
    ///   the app was deleted. A staged folder has only an empty state, so nothing is lost with it.
    /// - No key: start fresh. A folder that is there can never be opened. It goes only once the Keychain has
    ///   taken a new key, which it refuses while there is an old one.
    /// - A key that can't be read yet, as before the first unlock: throw, and change nothing.
    private func prepare() throws {
        let files = FileManager.default, staged = staged, found = try files.has(directory)
        if let key = try deviceKey.load() {
            if found {
                guard try files.has(staged.directory) else { return }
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

    func recover() throws -> (CipherDatabase, FileIdentity, Opened) {
        try prepare()
        let (database, file) = try open(key())
        // Inside the lock, so that nothing which another process stores meanwhile is taken for a leftover. What it
        // has only staged goes, and then it can't commit it. The delivery comes again.
        var opened = try database.write { access in
            let opened = try Self.load(access)
            try sweep(opened.state)
            return opened
        }
        var state = opened.state
        if state.releaseSaves() {
            // If this can't be stored, the notice goes out when its save has taken too long.
            let released = try? database.write { access in
                let opened = try Self.counter(access) == opened.counter ? opened : Self.load(access)
                var state = opened.state
                return state.releaseSaves() ? try commit(state, over: opened, in: access) : opened
            }
            if let released {
                opened = released
                countWrite()
            }
        }
        // The app may have ended between storing that a key is spent and cutting it from the log, or before it gave back
        // the space of what was deleted.
        database.truncateLog(shrinking: true)
        return (database, file, opened)
    }

    private func sweep(_ state: LocalState) throws {
        let files = FileManager.default, videoFiles = videoFiles
        if files.fileExists(atPath: videoFiles.root.path) || files.fileExists(atPath: scratch.path) {
            try videoFiles.prepare(sweeping: true)
            try videoFiles.recover(state)
        }
        let retained = Set(state.attachmentIDs.map(\.uuidString))
            .union(["", "-wal", "-shm"].map { file.lastPathComponent + $0 })
            .union([videoFiles.root.lastPathComponent])
        for name in try files.contentsOfDirectory(atPath: directory.path) where !retained.contains(name) {
            // Another process that is writing a file may have moved it already.
            do { try files.removeItem(at: directory.appending(path: name)) } catch CocoaError.fileNoSuchFile {}
        }
    }

    var written: Int { Self.writes.withLock { $0[directory.path, default: 0] } }
    func countWrite() { Self.writes.withLock { $0[directory.path, default: 0] += 1 } }

    static func counter(_ access: CipherDatabase.Access) throws -> Int64 {
        guard case .integer(let counter)? = try access.rows("SELECT value FROM meta WHERE key = 'counter'").first?.first
        else { throw CipherDatabase.Failure.unreadable }
        return counter
    }

    static func load(_ access: CipherDatabase.Access) throws -> Opened {
        var rows: StateRows.Rows = [:]
        for table in StateRows.tables {
            for row in try access.rows("SELECT key, value FROM \(table)") {
                guard case .text(let key) = row[0], case .blob(let value) = row[1] else { throw CipherDatabase.Failure.unreadable }
                rows[table, default: [:]][key] = value
            }
        }
        return try Opened(state: StateRows.state(from: rows), counter: counter(access))
    }

    /// Writes the rows that differ. They are stored once the lock is given up.
    func commit(_ state: LocalState, over previous: Opened, in access: CipherDatabase.Access,
                checkingSpace: Bool = false) throws -> Opened {
        for id in state.attachmentIDs {
            guard FileManager.default.isReadableFile(atPath: asset(id).path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        let diff = try StateRows.diff(from: previous.state, to: state)
        if checkingSpace { try videoFiles.requireSpace(diff.put.values.flatMap(\.values).reduce(0) { $0 + $1.count }) }
        for (table, rows) in diff.put where table != "history" {
            for (key, value) in rows {
                try access.run("INSERT INTO \(table) (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                               [.text(key), .blob(value)])
            }
        }
        for (key, value) in diff.put["history"] ?? [:] {
            // Memory would say that this message is stored.
            guard let item = UUID(uuidString: key).flatMap({ state.history[$0] }) else { throw CocoaError(.fileWriteUnknown) }
            let index = StateRows.index(of: item)
            try access.run("""
                INSERT INTO history (key, value, chat, position, ends) VALUES (?, ?, ?, ?, ?) ON CONFLICT (key) DO UPDATE
                SET value = excluded.value, chat = excluded.chat, position = excluded.position, ends = excluded.ends
                """, [.text(key), .blob(value), .text(index.chat), .integer(index.position), index.ends.map(SQLValue.integer) ?? .null])
        }
        for (table, keys) in diff.removed {
            for key in keys { try access.run("DELETE FROM \(table) WHERE key = ?", [.text(key)]) }
        }
        let next = Opened(state: state, counter: previous.counter + 1)
        try access.run("UPDATE meta SET value = ? WHERE key = 'counter'", [.integer(next.counter)])
        try beforeCommit()
        return next
    }

    func write(_ data: Data, publish: (URL) throws -> Void) throws {
        try ProtectedFiles.write(data, in: directory, using: writeFile, publish: publish)
    }
}
