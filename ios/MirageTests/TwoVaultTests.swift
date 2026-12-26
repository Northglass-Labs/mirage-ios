import SignalKit
import Synchronization
import XCTest
@testable import Mirage

/// Two vaults on one folder, as the app and its extension have them.
@MainActor
final class TwoVaultTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private var namespace: UUID { namespaces[0] }
    private var location: StoreLocation { .namespace(namespace) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
        }
    }

    private func vaults() throws -> (app: Vault, other: Vault) {
        (try Vault(location: location, moving: nil), try Vault(location: location, recovers: false))
    }

    private func name(in vault: Vault) async throws -> String? {
        try await vault.inspect { state, _ in state.friendRequestName }
    }

    /// Stores a name, but not before `release`.
    private func write(_ name: String, in vault: Vault, until release: DispatchSemaphore) async -> Task<Void, any Error> {
        let (writing, started) = AsyncStream<Void>.makeStream()
        let write = Task.detached {
            try await vault.transaction { state in
                state.friendRequestName = name
                started.yield()
                release.wait()
            }
        }
        var iterator = writing.makeAsyncIterator()
        _ = await iterator.next()
        return write
    }

    // MARK: Writing

    func testTwoVaultsNeverLoseEachOthersWrites() async throws {
        let (app, other) = try vaults(), me = UUID(), friend = UUID()
        let theirs = SignalEngine(id: friend, records: .init(), pins: [:]), bundle = try theirs.bootstrap(), key = bundle.identityKey
        let mine = SignalEngine(id: me, records: .init(), pins: [friend: key]), myKey = try mine.bootstrap().identityKey
        try mine.establish(bundle)
        let records = try mine.records()
        try await app.transaction { $0.records = records }

        @Sendable func write(in vault: Vault) async throws -> Packet {
            try await vault.transaction { state in
                let engine = SignalEngine(id: me, records: state.records, pins: [friend: key]), delivery = UUID()
                let packet = try engine.seal(Data(delivery.uuidString.utf8), to: friend)
                state.records = try engine.records()
                state.receipts[.delivery(sender: me, id: delivery)] = 1
                return packet
            }
        }
        var packets: [Packet] = []
        for _ in 0..<50 {
            // Left to themselves, one of them often writes everything before the other gets the lock.
            async let first = write(in: app), second = write(in: other)
            packets += try await [first, second]
        }
        let reader = SignalEngine(id: friend, records: try theirs.records(), pins: [me: myKey])
        let arrived = try packets.map { try UUID(uuidString: String(decoding: reader.open($0, from: me), as: UTF8.self)) }
        XCTAssertEqual(Set(arrived).count, 100)
        for vault in [app, other, try Vault(location: location, moving: nil)] {
            let recorded = try await vault.inspect { state, _ in Set(state.receipts.keys) }
            XCTAssertEqual(recorded, Set(arrived.compactMap { $0.map { .delivery(sender: me, id: $0) } }))
        }
    }

    func testAVaultSeesWhatTheOtherWroteBeforeItsBodyRuns() async throws {
        let (app, other) = try vaults()
        for (index, vault) in [app, other, other, app, other].enumerated() {
            let before = try await vault.transaction { state in
                defer { state.friendRequestName = "\(index)" }
                return state.friendRequestName
            }
            XCTAssertEqual(before, index == 0 ? nil : "\(index - 1)")
            for vault in [app, other] {
                let name = try await name(in: vault)
                XCTAssertEqual(name, "\(index)")
            }
        }
    }

    /// Takes the few seconds that a vault waits for the other one.
    func testAStoreThatStaysBusyRefusesAndChangesNothing() async throws {
        let (app, other) = try vaults()
        try await app.transaction { $0.friendRequestName = "Before" }
        let release = DispatchSemaphore(value: 0), write = await write("App", in: app, until: release)
        do {
            try await other.transaction { $0.friendRequestName = "Other" }
            XCTFail("Two wrote at once")
        } catch CipherDatabase.Failure.busy {}
        let during = try await name(in: other)
        XCTAssertEqual(during, "Before")
        release.signal()
        try await write.value
        let after = try await name(in: other)
        XCTAssertEqual(after, "App")
        try await other.transaction { $0.friendRequestName = ($0.friendRequestName ?? "") + ", then the other" }
        let last = try await name(in: app)
        XCTAssertEqual(last, "App, then the other")
    }

    // MARK: Opening

    /// The extension opens the store at every push, also while the app writes.
    func testOpeningDoesNotWaitForAWrite() async throws {
        let app = try Vault(location: location, moving: nil)
        try await app.transaction { $0.friendRequestName = "Before" }
        let release = DispatchSemaphore(value: 0), write = await write("After", in: app, until: release)
        let start = ContinuousClock.now, opening = Result { try Vault(location: location, recovers: false) }
        XCTAssertLessThan(.now - start, .seconds(1))
        // A failure must not leave the write waiting.
        var during: String?
        if let other = try? opening.get() { during = try? await name(in: other) }
        release.signal()
        try await write.value
        let after = try await name(in: opening.get())
        XCTAssertEqual(during, "Before")
        XCTAssertEqual(after, "After")
    }

    /// A later build can add one without raising the store's version.
    func testAMissingTableOrIndexIsAddedWhenAStoreIsOpened() async throws {
        let location = location, app = try Vault(location: location, moving: nil), stored = try StoredVault(namespace)
        func names() throws -> Set<[SQLValue]> {
            Set(try stored.database.read { try $0.rows("SELECT name FROM sqlite_master") })
        }
        let all = try names()
        for recovers in [false, true] {
            for removal in ["DROP TABLE receipts", "DROP INDEX history_by_end"] {
                try stored.database.write { try $0.run(removal) }
                XCTAssertLessThan(try names().count, all.count)
                _ = try Vault(location: location, recovers: recovers)
                XCTAssertEqual(try names(), all, removal)
            }
        }
        withExtendedLifetime(app) {}
    }

    // MARK: Another store in the same place

    func testReplacingTheAccountIsSeenByEveryVault() async throws {
        let first = try Vault(namespace: namespace), second = try Vault(namespace: namespace)
        func account(_ byte: UInt8) -> Account {
            Account(card: Card(id: UUID(), identityKey: Data([byte])), credential: Data([byte]), pending: [])
        }
        let old = account(1), new = account(2)
        for (account, writer) in [(old, first), (new, second)] {
            try await writer.transaction { $0.account = account }
            for vault in [first, second] {
                let seen = try await vault.inspect { state, _ in try state.enrolled().card }
                XCTAssertEqual(seen, account.card)
            }
        }
        // Started fresh in the same folder.
        try FileManager.default.removeItem(at: location.directory)
        let third = try Vault(namespace: namespace)
        for vault in [first, second, third] {
            let seen = try await vault.inspect { state, _ in state.account }
            XCTAssertNil(seen)
        }
        try await first.transaction { $0.account = new }
        let stored = try await third.inspect { state, _ in try state.enrolled().card }
        XCTAssertEqual(stored, new.card)
    }

    /// The files that a vault has open still take what it writes when they are gone, and lose it.
    func testNothingIsStoredInAFolderThatIsGone() async throws {
        let location = location, (app, other) = try vaults()
        try await app.transaction { $0.friendRequestName = "Before" }
        do {
            // It goes while the transaction runs.
            try await app.transaction { state in
                state.friendRequestName = "Lost"
                try FileManager.default.removeItem(at: location.directory)
            }
            XCTFail("Stored nowhere")
        } catch CocoaError.fileReadNoSuchFile {}
        for vault in [app, other] {
            do {
                try await vault.transaction { $0.friendRequestName = "Lost" }
                XCTFail("Stored nowhere")
            } catch CocoaError.fileReadNoSuchFile {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.directory.path))

        do {
            _ = try Vault(location: location, moving: nil)
            try await app.transaction { state in
                state.friendRequestName = "Lost"
                try FileManager.default.removeItem(at: location.directory)
                _ = try Vault(location: location, moving: nil)
            }
            XCTFail("Stored in the old file")
        } catch CocoaError.fileWriteUnknown {}
        for vault in [app, other] {
            let name = try await name(in: vault)
            XCTAssertNil(name)
        }
    }

    /// Otherwise it would take the new file for its own, and write to the old one.
    func testAVaultFindsOutThatTheStoreWasReplacedWhileItOpened() async throws {
        let location = location, notice = UUID(), friend = UUID(), isReplaced = Mutex(false)
        // An unfinished save makes the opening write, and so gives this test its moment.
        try await Vault(location: location, moving: nil).transaction { state in
            state.friendRequestName = "Before"
            state.pendingEvents = [SaveNotice.key(notice): PendingEvent(
                peer: friend, generation: UUID(), thread: .direct(friend),
                kind: .saved(notice: notice, ItemReference(author: friend, message: UUID()), .photo),
                deliveryID: UUID(), expiresAt: 1_000, save: UnfinishedSave(until: 1_000))]
        }
        let vault = try Vault(location: location, moving: nil, beforeCommit: {
            guard isReplaced.withLock({ let was = $0; $0 = true; return !was }) else { return }
            try FileManager.default.removeItem(at: location.directory)
            _ = try Vault(location: location, moving: nil)
        })
        XCTAssertTrue(isReplaced.withLock { $0 })
        let found = try await name(in: vault)
        XCTAssertNil(found)
        try await vault.transaction { $0.friendRequestName = "After" }
        let stored = try await name(in: Vault(location: location, moving: nil))
        XCTAssertEqual(stored, "After")
    }

    // MARK: Hearing of it

    func testReadingElsewhereTellsWhetherTheStateChanged() async throws {
        let vault = try Vault(location: location, moving: nil), stored = try StoredVault(namespace)
        var changed = try await vault.readElsewhere()
        XCTAssertFalse(changed)
        let before = try await vault.inspect { state, _ in state }
        var after = before
        after.friendRequestName = "From elsewhere"
        try stored.store(after, over: before)
        changed = try await vault.readElsewhere()
        XCTAssertTrue(changed)
        changed = try await vault.readElsewhere()
        XCTAssertFalse(changed)
        // A commit after which everything is as it was.
        try stored.store(after, over: after)
        changed = try await vault.readElsewhere()
        XCTAssertFalse(changed)
        let name = try await name(in: vault)
        XCTAssertEqual(name, "From elsewhere")
    }

    func testASignalIsHeardUnderItsNameOnly() async throws {
        let name = UUID().uuidString, own = ProcessSignal(name: name + ".changed"), foreign = ProcessSignal(name: name)
        let heard = Mutex<[String]>([])
        own.observe { heard.withLock { $0.append("own") } }
        foreign.observe { heard.withLock { $0.append("foreign") } }
        // Another one with this name, as another process has it.
        for (signal, expected) in [(ProcessSignal(name: name + ".changed"), ["own"]), (foreign, ["own", "foreign"])] {
            signal.post()
            for _ in 0..<100 where heard.withLock({ $0.count }) < expected.count { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(heard.withLock { $0 }, expected)
        }
    }

    private func phones() async throws -> (app: GroupPhone, friend: GroupPhone, group: UUID) {
        let phones = try await GroupMailbox().phones(namespaces)
        return (phones.0, phones.1, try await phones.0.service.create(title: "Group", peers: [phones.1.id, phones.2.id]))
    }

    /// A contact of the group is suspended anew, then its key changes.
    func testAViewEndsWithWhatIsReadFromTheOtherVault() async throws {
        let (app, friend, id) = try await phones(), stored = try StoredVault(namespace)
        let calls: [(String, (Vault) async throws -> Void)] = [
            ("inspect", { _ = try await $0.inspect { state, _ in state.contacts.count } }),
            ("transaction", { try await $0.transaction { _ in } }),
            ("readElsewhere", { try await $0.readElsewhere() })
        ]
        for (name, read) in calls {
            let group = await app.vault.viewingAccess(for: .group(id)), direct = await app.vault.viewingAccess(for: friend.id)
            var old = try await app.state(), new = old
            new.contacts[friend.id] = Contact(card: friend.card, isFriend: true, localVerified: true, remoteVerified: true)
            try stored.store(new, over: old)
            try await read(app.vault)
            XCTAssertFalse(group.isValid, name)
            XCTAssertTrue(direct.isValid, name)
            old = new
            new.contacts[friend.id]?.changed = true
            try stored.store(new, over: old)
            try await read(app.vault)
            XCTAssertFalse(direct.isValid, name)
            try stored.store(old, over: new)
        }
    }

    /// The other vault's commit is enough. Nobody asks this one for anything.
    func testAViewEndsWhenTheOtherVaultChangesTheGroup() async throws {
        let (app, friend, id) = try await phones(), other = try Vault(location: location, recovers: false)
        let group = await app.vault.viewingAccess(for: .group(id)), direct = await app.vault.viewingAccess(for: friend.id)
        let audience = try await app.state().audience(for: id)
        try await GroupService(vault: other, relay: app.relay).remove(friend.id, from: audience)
        for _ in 0..<100 where group.isValid { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(group.isValid)
        XCTAssertTrue(direct.isValid)
    }
}
