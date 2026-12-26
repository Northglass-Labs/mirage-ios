import CommonCrypto
import CryptoKit
import Security
import SignalKit
import Synchronization
import XCTest
@testable import Mirage

@MainActor
final class VaultTests: XCTestCase {
    private let namespace = UUID()
    private var directory: URL { URL.applicationSupportDirectory.appending(path: namespace.uuidString) }
    private var staging: URL { directory.appendingPathExtension("creating") }
    private var file: URL { directory.appending(path: "store.sqlite") }
    private var log: URL { directory.appending(path: "store.sqlite-wal") }

    private func deleteKey() -> OSStatus {
        SecItemDelete([kSecClass: kSecClassGenericPassword,
                       kSecAttrService: "Mirage.Store",
                       kSecAttrAccount: namespace.uuidString] as CFDictionary)
    }

    override func tearDown() async throws {
        _ = deleteKey()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: staging)
    }

    private func storedKey() throws -> SymmetricKey? { try DeviceKey(account: namespace.uuidString).load() }

    /// What iOS does with the app's files when the app is deleted. The Keychain stays.
    private func deleteFiles() throws {
        for folder in [directory, staging] where FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    private func contents() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) }

    private func name(in vault: Vault) async throws -> String? {
        try await vault.inspect { state, _ in state.friendRequestName }
    }

    private struct Projection: Sendable {
        let records: Data

        init(_ state: LocalState) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            records = try encoder.encode(state.records)
        }
    }

    func testInterruptedCreationResumesOnlyFromStaging() throws {
        let files = FileManager.default
        let staged = staging
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        let incomplete = staged.appending(path: ".pending-partial")
        try Data([1]).write(to: incomplete)
        _ = try Vault(namespace: namespace)
        XCTAssertFalse(files.fileExists(atPath: staged.path))
        // Whatever is created gets a key of its own.
        let initial = try XCTUnwrap(storedKey())
        try files.moveItem(at: directory, to: staged)
        _ = try Vault(namespace: namespace)
        XCTAssertEqual(try storedKey(), initial)
        XCTAssertFalse(files.fileExists(atPath: staged.path))
        try checkProtection(directory)
        try checkProtection(file)
    }

    func testAnAppDeletedAndInstalledAgainStartsFresh() async throws {
        let first = try Vault(namespace: namespace)
        try await first.transaction { $0.friendRequestName = "Before" }
        let before = try XCTUnwrap(storedKey())
        try deleteFiles()

        let second = try Vault(namespace: namespace)
        let name = try await name(in: second)
        XCTAssertNil(name)
        let after = try XCTUnwrap(storedKey())
        XCTAssertNotEqual(after, before)
        try await second.transaction { $0.friendRequestName = "After" }
        let reopened = try await self.name(in: Vault(namespace: namespace))
        XCTAssertEqual(reopened, "After")
        XCTAssertEqual(try storedKey(), after)
    }

    /// A first launch stages an empty state. When the key doesn't open it, or it's gone, nothing is lost.
    func testAStagedStateThatNothingOpensStartsFresh() async throws {
        let files = FileManager.default
        for damage in ["missing", "another key", "cut short"] {
            _ = try Vault(namespace: namespace)
            let before = try XCTUnwrap(storedKey())
            try files.moveItem(at: directory, to: staging)
            let staged = staging.appending(path: "store.sqlite")
            switch damage {
            case "missing": try files.removeItem(at: staged)
            case "another key":
                try files.removeItem(at: staged)
                let other = try CipherDatabase(file: staged, secret: Data(repeating: 1, count: CipherDatabase.secretLength))
                try other.write { try $0.run("PRAGMA user_version = 1") }
            default: try Data([1]).write(to: staged)
            }
            let name = try await name(in: Vault(namespace: namespace))
            XCTAssertNil(name, damage)
            XCTAssertNotEqual(try XCTUnwrap(storedKey()), before, damage)
            XCTAssertFalse(files.fileExists(atPath: staging.path), damage)
            try deleteFiles()
        }
    }

    func testAStagedFolderThatCannotBeRemovedDoesNotStopTheLaunch() async throws {
        let files = FileManager.default
        try await Vault(namespace: namespace).transaction { $0.friendRequestName = "Before" }
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        try files.setAttributes([.immutable: true], ofItemAtPath: staging.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: staging.path) }
        let name = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(name, "Before")
        XCTAssertTrue(files.fileExists(atPath: staging.path))
        try files.setAttributes([.immutable: false], ofItemAtPath: staging.path)
        _ = try Vault(namespace: namespace)
        XCTAssertFalse(files.fileExists(atPath: staging.path))
    }

    /// Nothing can open what has lost its key.
    func testFilesWithoutTheirKeyStartFresh() async throws {
        let first = try Vault(namespace: namespace)
        let id = UUID()
        try await first.stage(Data([1]), id: id)
        try await first.transaction { $0.attachmentIDs = [id]; $0.friendRequestName = "Before" }
        let before = try XCTUnwrap(storedKey())
        XCTAssertEqual(deleteKey(), errSecSuccess)

        let second = try Vault(namespace: namespace)
        let name = try await name(in: second)
        XCTAssertNil(name)
        XCTAssertNotEqual(try XCTUnwrap(storedKey()), before)
        XCTAssertEqual(try contents(), ["store.sqlite", "store.sqlite-wal", "store.sqlite-shm"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        try checkProtection(directory)
        try checkProtection(file)
    }

    /// The new key is stored before the old files go. A launch cut off in between is finished by the next one.
    func testStartingFreshBesideOldFilesCanBeInterrupted() async throws {
        let files = FileManager.default
        for removed in [false, true] {
            let old = try Vault(namespace: namespace)
            try await old.transaction { $0.friendRequestName = "Before" }
            let aside = directory.appendingPathExtension("aside")
            try files.moveItem(at: directory, to: aside)
            XCTAssertEqual(deleteKey(), errSecSuccess)
            _ = try Vault(namespace: namespace)
            let key = try XCTUnwrap(storedKey())
            try files.moveItem(at: directory, to: staging)
            try files.moveItem(at: aside, to: directory)
            if removed { try files.removeItem(at: file) }

            let name = try await name(in: Vault(namespace: namespace))
            XCTAssertNil(name)
            XCTAssertEqual(try storedKey(), key)
            XCTAssertFalse(files.fileExists(atPath: staging.path))
            try deleteFiles()
            XCTAssertEqual(deleteKey(), errSecSuccess)
        }
    }

    /// Before the first unlock the Keychain gives no key, and takes none.
    func testNothingIsReplacedUntilTheKeychainTakesANewKey() async throws {
        let account = namespace.uuidString
        let first = try Vault(namespace: namespace)
        try await first.transaction { $0.friendRequestName = "Before" }
        await first.cutLogNow() // Everything is in the file then.
        let bytes = try Data(contentsOf: file)
        let key = try storedKey()

        // The Keychain finds nothing, though the key is there. It refuses a second one in its place.
        XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: DeviceKey(account: account, copy: { _, _ in errSecItemNotFound })))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try storedKey(), key)
        let kept = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(kept, "Before")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))

        XCTAssertEqual(deleteKey(), errSecSuccess)
        for status in [errSecNotAvailable, errSecInteractionNotAllowed] {
            XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: DeviceKey(account: account, add: { _ in status })))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testALockedIPhoneChangesNothing() async throws {
        let files = FileManager.default
        let locked = DeviceKey(account: namespace.uuidString, copy: { _, _ in errSecInteractionNotAllowed },
                               add: { _ in errSecInteractionNotAllowed })
        let first = try Vault(namespace: namespace)
        try await first.transaction { $0.friendRequestName = "Before" }
        let key = try storedKey()

        XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: locked))
        let kept = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(kept, "Before")

        try files.moveItem(at: directory, to: staging)
        XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: locked))
        let resumed = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(resumed, "Before")

        try deleteFiles()
        XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: locked))
        XCTAssertEqual(try storedKey(), key)
        XCTAssertFalse(files.fileExists(atPath: directory.path))
    }

    func testAStoreNeedsNoPasscode() throws {
        let refusing = DeviceKey(account: namespace.uuidString, add: { attributes in
            (attributes as NSDictionary)[kSecAttrAccessible] as? String == kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String
                ? errSecNotAvailable : SecItemAdd(attributes, nil)
        })
        XCTAssertNoThrow(try Vault(namespace: namespace, deviceKey: refusing))
        XCTAssertNotNil(try storedKey())
    }

    func testAKeyIsAskedForInTheGroupThatSharesIt() throws {
        for group in [nil, "group.example"] {
            let asked = Mutex<[String?]>([]), account = namespace.uuidString
            let note: @Sendable (CFDictionary) -> Void = { query in
                let group = (query as NSDictionary)[kSecAttrAccessGroup] as? String
                asked.withLock { $0.append(group) }
            }
            let key = DeviceKey(account: account, group: group, copy: { query, _ in note(query); return errSecItemNotFound },
                                add: { note($0); return errSecSuccess })
            XCTAssertNil(try key.load())
            try key.create(SymmetricKey(data: random(DeviceKey.length)))
            XCTAssertEqual(asked.withLock { $0 }, [group, group])
        }
    }

    func testWithoutAnAppGroupTheStoreIsTheAppsOwn() {
        for group in [nil, ""] {
            let location = StoreLocation.standard(appGroup: group)
            XCTAssertEqual(location, StoreLocation(directory: URL.applicationSupportDirectory.appending(path: "Store"), keychainGroup: nil))
        }
    }

    /// Recordings and chosen photos are clear files.
    func testNothingClearGoesToASharedFolder() {
        let shared = StoreLocation(directory: directory, keychainGroup: "group.example")
        XCTAssertFalse(shared.scratch.path.hasPrefix(directory.path))
        XCTAssertTrue(shared.scratch.path.hasPrefix(URL.applicationSupportDirectory.path))
    }

    // MARK: Opening without recovery

    func testOnlyTheAppCreatesAStore() throws {
        let location = StoreLocation.namespace(namespace), files = FileManager.default
        XCTAssertThrowsError(try Vault(location: location, recovers: false)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        XCTAssertFalse(files.fileExists(atPath: directory.path))
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Vault(location: location, recovers: false)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        XCTAssertEqual(try contents(), [])
        XCTAssertFalse(files.fileExists(atPath: staging.path))
        XCTAssertNil(try storedKey())
    }

    func testOnlyTheAppRemovesWhatIsLeftOver() async throws {
        let location = StoreLocation.namespace(namespace), app = try Vault(location: location, moving: nil), photo = UUID()
        try await app.transaction { $0.friendRequestName = "Before" }
        // The app is about to store this one.
        try await app.stage(Data([1]), id: photo)
        try Data([1]).write(to: app.videoFiles.scratch.appending(path: "recording"))
        let other = try Vault(location: location, recovers: false)
        let name = try await name(in: other)
        XCTAssertEqual(name, "Before")
        XCTAssertTrue(try contents().contains(photo.uuidString))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.videoFiles.scratch.path), ["recording"])
        _ = try Vault(location: location, moving: nil)
        XCTAssertFalse(try contents().contains(photo.uuidString))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.videoFiles.scratch.path), [])
    }

    /// What another process stores while the app opens is no leftover.
    func testOpeningKeepsWhatIsStoredMeanwhile() async throws {
        let location = StoreLocation.namespace(namespace), friend = UUID()
        // Reading these takes a while.
        try await Vault(location: location, moving: nil).transaction { state in
            for _ in 0..<500 {
                state.record(.text("Hello"), id: UUID(), peer: friend, issuedAt: 1_000, outgoing: false, policy: .initial)
            }
        }
        let other = try Vault(location: location, recovers: false), done = Mutex(false)
        let opening = Task.detached {
            while !done.withLock({ $0 }) { _ = try Vault(location: location, moving: nil) }
        }
        var stored: Set<UUID> = []
        for _ in 0..<100 {
            let id = UUID()
            do {
                try await other.transaction(staging: Data([1]), id: id) { _ = $0.attachmentIDs.insert(id) }
                stored.insert(id)
            } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
                // It was removed before it was stored. Then nothing refers to it, and the delivery comes again.
            }
        }
        done.withLock { $0 = true }
        try await opening.value
        XCTAssertFalse(stored.isEmpty)
        XCTAssertEqual(stored.subtracting(try contents().compactMap(UUID.init)), [])
        let referenced = try await Vault(location: location, moving: nil).inspect { state, _ in state.attachmentIDs }
        XCTAssertEqual(referenced, stored)
    }

    func testFailedFirstWriteCanBeRetried() throws {
        XCTAssertThrowsError(try Vault(namespace: namespace, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) }))
        XCTAssertNoThrow(try Vault(namespace: namespace))
    }

    func testFailedCommitIsInvisible() async throws {
        let vault = try Vault(namespace: namespace)
        let before = try await vault.transaction { state in
            let engine = SignalEngine(id: UUID(), records: state.records, pins: [:])
            _ = try engine.bootstrap()
            state.records = try engine.records()
            return try Projection(state)
        }
        let stored = try StoredVault(namespace), rows = try stored.rows(), counter = try stored.counter()
        let failing = try Vault(namespace: namespace, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        do {
            try await failing.transaction { $0.records = SignalRecords() }
            XCTFail("Disk full should abort the transaction")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertEqual(try stored.rows(), rows)
        XCTAssertEqual(try stored.counter(), counter)
        let remembered = try await failing.inspect { state, _ in try Projection(state) }
        XCTAssertEqual(remembered.records, before.records)
        let restarted = try Vault(namespace: namespace)
        let reloaded = try await restarted.transaction { try Projection($0) }
        XCTAssertEqual(reloaded.records, before.records)
    }

    /// SQLite makes the log and its index itself. They are left out of a backup with their folder.
    private func checkProtection(_ url: URL, isInFolder: Bool = false) throws {
        let excluded = isInFolder ? url.deletingLastPathComponent() : url
        XCTAssertEqual(try excluded.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let protection = attributes[.protectionKey] as? FileProtectionType
        XCTAssertEqual(protection, FileProtectionType.completeUntilFirstUserAuthentication)
        #endif
    }

    func testProtection() async throws {
        // The simulator omits NSFileProtectionKey, so also inspect each actual write. SQLite fills the file that was written.
        let vault = try Vault(namespace: namespace, writeFile: { bytes, url, options in
            XCTAssertTrue(options.contains(.completeFileProtectionUntilFirstUserAuthentication))
            try bytes.write(to: url, options: options)
        })
        var item: CFTypeRef?
        let query = [kSecClass: kSecClassGenericPassword,
                     kSecAttrService: "Mirage.Store",
                     kSecAttrAccount: namespace.uuidString,
                     kSecReturnAttributes: true] as CFDictionary
        XCTAssertEqual(SecItemCopyMatching(query, &item), errSecSuccess)
        let attributes = try XCTUnwrap(item as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        for url in [directory, file, try vault.videoFiles.root] { try checkProtection(url) }
        let index = directory.appending(path: "store.sqlite-shm")
        for url in [log, index] { try checkProtection(url, isInFolder: true) }
        let knownKeyBytes = try await vault.transaction { state in
            let engine = SignalEngine(id: UUID(), records: state.records, pins: [:])
            _ = try engine.bootstrap()
            state.records = try engine.records()
            struct Identity: Decodable { let identity: Data }
            let serialized = try PropertyListEncoder().encode(state.records)
            return try PropertyListDecoder().decode(Identity.self, from: serialized).identity
        }
        XCTAssertNil(try Data(contentsOf: log).range(of: knownKeyBytes))
        XCTAssertTrue(try holds(knownKeyBytes, in: log), "It is there, encrypted")
        await vault.cutLogNow()
        try checkProtection(file)
        XCTAssertNil(try Data(contentsOf: file).range(of: knownKeyBytes))
        XCTAssertTrue(try holds(knownKeyBytes, in: file), "It is there, encrypted")
        let id = UUID()
        try await vault.stage(Data([1]), id: id)
        try checkProtection(directory.appending(path: id.uuidString))
        try await vault.transaction { $0.attachmentIDs = [id] }
        let arriving = try vault.arrivingFile(), photo = UUID()
        try checkProtection(arriving)
        try await vault.transaction(adopting: arriving, id: photo) { _ = $0.attachmentIDs.insert(photo) }
        try checkProtection(directory.appending(path: photo.uuidString))
        try checkProtection(file)
        for url in [log, index] { try checkProtection(url, isInFolder: true) }
    }

    func testRecoveryPreservesOnlyCommittedAssets() async throws {
        let vault = try Vault(namespace: namespace)
        let id = UUID(), orphan = UUID()
        try await vault.stage(Data([1]), id: id)
        do {
            try await vault.stage(Data([2]), id: id)
            XCTFail("Overwrote immutable asset")
        } catch {}
        try await vault.transaction { $0.attachmentIDs = [id] }
        try await vault.stage(Data([3]), id: orphan)
        let restarted = try Vault(namespace: namespace)
        let bytes = try await restarted.read(id)
        XCTAssertEqual(bytes, Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: orphan.uuidString).path))
        do {
            try await restarted.transaction { $0.attachmentIDs = [orphan] }
            XCTFail("Committed missing asset")
        } catch {}
    }

    func testRecoveryKeepsTheDatabaseAndTheVideos() async throws {
        let first = try Vault(namespace: namespace)
        _ = try first.videoFiles
        try await first.transaction { $0.friendRequestName = "Before" }
        try Data([1]).write(to: directory.appending(path: "leftover"))
        XCTAssertGreaterThan(try size(log), 0)
        let name = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(name, "Before")
        XCTAssertEqual(try contents(), ["store.sqlite", "store.sqlite-wal", "store.sqlite-shm", "videos"])
    }

    func testADatabaseOfANewerBuildIsRefusedAndLeftAsItIs() async throws {
        try await Vault(namespace: namespace).transaction { $0.friendRequestName = "Before" }
        let key = try storedKey()
        func setVersion(_ version: Int) throws {
            let database = try StoredVault(namespace).database
            try database.write { try $0.run("PRAGMA user_version = \(version)") }
            database.truncateLog()
        }
        try setVersion(2)
        let bytes = try Data(contentsOf: file)
        XCTAssertThrowsError(try Vault(namespace: namespace)) { XCTAssertNotEqual($0 as? CipherDatabase.Failure, .unreadable) }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        // Not even beside a staged folder, which would take its place if this one were lost.
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try storedKey(), key)
        try setVersion(1)
        let name = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(name, "Before")
    }

    // MARK: What stays opened

    func testATransactionThatChangesNothingWritesNothing() async throws {
        let vault = try Vault(namespace: namespace)
        try await vault.transaction { $0.friendRequestName = "Before" }
        await vault.cutLogNow()
        let stored = try StoredVault(namespace), before = try stored.counter(), writes = vault.writes
        try await vault.transaction { _ in }
        // The same value, and a collection that was made again.
        try await vault.transaction { state in
            state.friendRequestName = "Before"
            state.receipts = state.receipts.filter { $0.value > 0 }
        }
        XCTAssertEqual(try size(log), 0)
        XCTAssertEqual(try stored.counter(), before)
        XCTAssertEqual(vault.writes, writes)
        // The first change since is written.
        try await vault.transaction { $0.friendRequestName = "After" }
        XCTAssertGreaterThan(try size(log), 0)
        XCTAssertNotEqual(try stored.counter(), before)
        XCTAssertGreaterThan(vault.writes, writes)
        let reopened = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(reopened, "After")
    }

    func testAChangedMessageWritesOneRow() async throws {
        let vault = try Vault(namespace: namespace), friend = UUID(), ids = (0..<50).map { _ in UUID() }
        try await vault.transaction { state in
            state.friendRequestName = "Before"
            for id in ids {
                state.record(.text("Hello"), id: id, peer: friend, issuedAt: 1_000, outgoing: false, policy: .initial)
            }
        }
        let stored = try StoredVault(namespace), before = try stored.rows()
        XCTAssertEqual(before["history"]?.count, 50)
        try await vault.transaction { $0.history[ids[7]]?.seenAt = Date(timeIntervalSince1970: 2) }
        let after = try stored.rows()
        let changed = after.flatMap { table, rows in Set(rows).subtracting(before[table] ?? []).map { [.text(table)] + $0.prefix(1) } }
        XCTAssertEqual(changed, [[.text("history"), .text(ids[7].uuidString)]])
        XCTAssertEqual(after.mapValues(\.count), before.mapValues(\.count))
        try await vault.transaction { $0.history[ids[7]] = nil }
        XCTAssertEqual(try stored.rows()["history"], after["history"]?.filter { $0[0] != .text(ids[7].uuidString) })
    }

    func testEveryVaultSeesWhatAnotherOneWrote() async throws {
        let first = try Vault(namespace: namespace), second = try Vault(namespace: namespace)
        for value in ["One", "Two", "Three"] {
            try await first.transaction { $0.friendRequestName = value }
            let seen = try await name(in: second)
            XCTAssertEqual(seen, value)
            let writer = value == "Two" ? first : second
            // A write goes on from what the other one wrote.
            try await writer.transaction { $0.friendRequestName = ($0.friendRequestName ?? "") + "+" }
            for vault in [first, second] {
                let name = try await name(in: vault)
                XCTAssertEqual(name, value + "+")
            }
        }
    }

    func testATransactionThatThrowsChangesNothing() async throws {
        let failing = Mutex(false)
        let vault = try Vault(namespace: namespace, beforeCommit: {
            if failing.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        try await vault.transaction { $0.friendRequestName = "Before" }
        let stored = try StoredVault(namespace), before = try stored.counter()
        do {
            try await vault.transaction { state in
                state.friendRequestName = "Never"
                throw CancellationError()
            }
            XCTFail("It threw")
        } catch is CancellationError {}
        let thrown = try await name(in: vault)
        XCTAssertEqual(thrown, "Before")
        failing.withLock { $0 = true }
        do {
            try await vault.transaction { $0.friendRequestName = "Not stored" }
            XCTFail("There was no room")
        } catch CocoaError.fileWriteOutOfSpace {}
        let unwritten = try await name(in: vault)
        XCTAssertEqual(unwritten, "Before")
        XCTAssertEqual(try stored.counter(), before)
        failing.withLock { $0 = false }
        try await vault.transaction { $0.friendRequestName = ($0.friendRequestName ?? "") + "+" }
        let after = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(after, "Before+")
    }

    /// Prints how long reads, transactions and refreshes take. Only the texts change anything.
    func testALargeVaultThatNothingChanges() async throws {
        let vault = try Vault(namespace: namespace)
        let me = UUID(), friends = (0..<20).map { _ in UUID() }, now = Int64(Date().timeIntervalSince1970 * 1000)
        try await vault.transaction { state in
            let engine = SignalEngine(id: me, records: state.records, pins: [:])
            var card: Card?
            for _ in friends { card = Card(id: me, identityKey: try engine.bootstrap().identityKey) }
            state.records = try engine.records()
            state.account = Account(card: card!, credential: Data(count: 32), pending: [])
            state.username = Username(name: "Morgan", at: 2)
            for id in friends {
                state.contacts[id] = Contact(card: Card(id: id, identityKey: Data(count: 33)), isFriend: true,
                                             localVerified: true, remoteVerified: true)
            }
            for index in 0..<2_000 {
                state.record(.text("Message \(index) of a chat that goes on for a while."), id: UUID(), peer: friends[index % 20],
                             issuedAt: now - Int64(index), outgoing: index.isMultiple(of: 2), policy: .initial, message: UUID())
            }
        }
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.notConnectedToInternet) }
        let session = Session(vault: vault, relay: relay, camera: Camera())
        session.active = true
        await session.refresh()
        XCTAssertEqual(session.inbox.friends.count, 20)

        var measured: [String] = []
        func measure(_ what: String, times: Int, _ work: () async throws -> Void) async throws -> Int {
            let start = vault.writes
            let time = try await ContinuousClock().measure { for _ in 0..<times { try await work() } }
            let commits = vault.writes - start
            measured.append("\(times) \(what): \(time.formatted(.units(allowed: [.milliseconds]))), \(commits) commits")
            return commits
        }
        _ = try await measure("reads", times: 100) { _ = try await vault.inspect { state, _ in state.history.count } }
        let unchanged = try await measure("transactions", times: 100) { try await vault.transaction { _ in } }
        let refreshes = try await measure("refreshes", times: 10) { await session.refresh() }
        let texts = try await measure("texts", times: 100) {
            try await vault.transaction { state in
                state.record(.text("One more"), id: UUID(), peer: friends[0], issuedAt: now, outgoing: true, policy: .initial)
            }
        }
        print("VAULT", measured.joined(separator: "; "))
        XCTAssertEqual(texts, 100)
        XCTAssertEqual(unchanged, 0)
        XCTAssertEqual(refreshes, 0)
    }

    /// The memory that iOS counts for this process, in bytes.
    private nonisolated static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// What the process has allocated. The footprint can stay the same when freed memory is used again, and this can't.
    private nonisolated static func allocated() -> Int {
        var info = malloc_statistics_t()
        malloc_zone_statistics(nil, &info)
        return info.size_in_use
    }

    /// What it costs the extension to open the store, which holds every row twice for a moment. iOS ends an extension that
    /// needs too much. A simulator has no such limit, so this is an estimate beside a look at a phone.
    func testWhatOpeningTheStoreCostsInMemory() async throws {
        let app = try Vault(namespace: namespace), location = StoreLocation.namespace(namespace)
        let friends = (0..<20).map { _ in UUID() }, now = Int64(Date().timeIntervalSince1970 * 1000)
        try await app.transaction { state in
            for id in friends {
                state.contacts[id] = Contact(card: Card(id: id, identityKey: Data(count: 33)), isFriend: true,
                                             localVerified: true, remoteVerified: true)
            }
        }
        func bytes() throws -> Int { try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0 }
        func inMiB(_ bytes: Int) -> String { (Double(bytes) / 1_048_576).formatted(.number.precision(.fractionLength(1))) + " MiB" }
        var count = 0
        for size in [1, 4, 8] {
            while try bytes() < size << 20 {
                try await app.transaction { [count] state in
                    for index in count..<count + 500 {
                        state.record(.text("Message \(index) of a chat that goes on for a while."), id: UUID(), peer: friends[index % 20],
                                     issuedAt: now - Int64(index), outgoing: index.isMultiple(of: 2), policy: .initial, message: UUID())
                    }
                }
                count += 500
                await app.cutLogNow()
            }
            malloc_zone_pressure_relief(nil, 0)
            let before = [Self.footprint(), Self.allocated()], highest = Shared(before), isOver = Shared(false)
            @Sendable func look() {
                let now = [Self.footprint(), Self.allocated()]
                highest.update { $0 = zip($0, now).map(max) }
            }
            Thread {
                while !isOver.value {
                    look()
                    usleep(200)
                }
            }.start()
            let opened = try Vault(location: location, recovers: false)
            let read = try await opened.inspect { state, _ in state.history.count }
            let after = [Self.footprint(), Self.allocated()]
            look()
            isOver.value = true
            XCTAssertEqual(read, count)
            let most = highest.value
            for (index, what) in ["footprint", "allocated"].enumerated() {
                XCTAssertGreaterThan(before[index], 0, what)
                print("MEMORY A store of \(inMiB(try bytes())) with \(count) texts, \(what): \(inMiB(before[index])) before,",
                      "\(inMiB(after[index])) after, \(inMiB(most[index])) at the most: \(inMiB(after[index] - before[index])) more,",
                      "and up to \(inMiB(most[index] - before[index])) while it opened")
                if size == 4 { XCTAssertLessThan(most[index] - before[index], 100 << 20, what) }
            }
        }
    }

    /// The extension opens nothing that is larger than its limit, so what is gone must not count for good.
    func testALaunchGivesBackWhatIsFree() async throws {
        let vault = try Vault(namespace: namespace), friend = UUID()
        XCTAssertEqual(try StoredVault(namespace).database.read { try $0.rows("PRAGMA auto_vacuum") }, [[.integer(2)]])
        try await vault.transaction { state in
            state.friendRequestName = "Before"
            for index in 0..<2_000 {
                state.record(.text("Message \(index)"), id: UUID(), peer: friend, issuedAt: 1_000, outgoing: false, policy: .initial)
            }
        }
        await vault.cutLogNow()
        let full = try size(file)
        try await vault.transaction { $0.history = [:] }
        // Mirage ended before it could give anything back.
        await vault.cutLogNow()
        XCTAssertEqual(try size(file), full)
        let next = try Vault(namespace: namespace), name = try await name(in: next)
        XCTAssertEqual(name, "Before")
        XCTAssertLessThan(try size(file), full / 4)
        XCTAssertEqual(try size(log), 0)
        // The first one goes on with it.
        try await vault.transaction { $0.friendRequestName = "After" }
        let after = try await self.name(in: next)
        XCTAssertEqual(after, "After")
    }

    func testACorruptOrMissingDatabaseStopsRecovery() throws {
        _ = try Vault(namespace: namespace)
        let key = try storedKey()
        var bytes = try Data(contentsOf: file)
        bytes[100] ^= 1
        try bytes.write(to: file)
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Not an empty one in its place")
        XCTAssertEqual(try storedKey(), key)
    }

    // MARK: What the log keeps

    private func size(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }

    /// Whether the decrypted pages of the database or of its log hold these bytes. A row can go on in another page,
    /// so half of them is enough.
    private func holds(_ secret: Data, in url: URL) throws -> Bool {
        // Each page ends with its IV and a tag. The first 32 bytes of the database aren't encrypted.
        let page = 4096, reserved = 80, clear = 32
        let key = try XCTUnwrap(storedKey()).withUnsafeBytes { Data($0.prefix(32)) }
        let bytes = try Data(contentsOf: url), isLog = url == log
        var position = isLog ? 32 : 0, content = Data()
        while position + (isLog ? 24 : 0) + page <= bytes.count {
            var isFirst = position == 0
            if isLog {
                isFirst = Data(bytes[position..<position + 4]) == Data([0, 0, 0, 1])
                position += 24
            }
            let stored = Data(bytes[position..<position + page])
            let sealed = Data(stored[(isFirst ? clear : 0)..<page - reserved]), iv = Data(stored[(page - reserved)..<(page - reserved + 16)])
            var opened = Data(count: sealed.count), count = 0
            let status = opened.withUnsafeMutableBytes { output in
                key.withUnsafeBytes { key in iv.withUnsafeBytes { iv in sealed.withUnsafeBytes { sealed in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key.baseAddress, key.count, iv.baseAddress,
                            sealed.baseAddress, sealed.count, output.baseAddress, output.count, &count)
                } } }
            }
            XCTAssertEqual(Int(status), kCCSuccess)
            content += opened
            position += page
        }
        return content.range(of: secret.prefix(16)) != nil || content.range(of: secret.suffix(16)) != nil
    }

    private func random(_ count: Int) -> Data { SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) } }

    private func photo(_ key: Data) throws -> StoredPhoto {
        StoredPhoto(snap: try Snap(senderID: UUID(), recipientID: UUID(), issuedAt: 1_000_000, digest: random(32), key: key,
                                   seconds: nil, retention: .replay), assetID: UUID())
    }

    func testSpendingAKeyCutsTheLogAtOnce() async throws {
        let vault = try Vault(namespace: namespace), id = UUID()
        let me = Card(id: UUID(), identityKey: Data()), friend = Card(id: UUID(), identityKey: Data())
        let photos = (0..<40).map { _ in random(32) }, video = random(32), waiting = random(32), sent = random(32), story = random(32)
        let manifest = VideoManifest(parts: [.init(index: 0, size: 100, digest: random(32))])
        let videos = [video, waiting, sent].map { key in
            VideoDescriptor(manifest: manifest, key: key, sender: friend, recipient: me, context: nil, messageID: UUID(),
                            deliveryID: UUID(), issuedAt: 1_000_000, expiresAt: 2_000_000, quality: .hd30, hasAudio: false,
                            durationMS: 1_000, retention: .replay, playback: .once, policy: .initial)
        }
        let envelope = Envelope(deliveryID: id.relayID, recipient: me.id.relayID, expiresAt: 2_000_000, kind: 2, packet: Data([1]),
                                attachmentID: nil, ciphertext: nil, sender: friend.id.relayID)
        let inbox = try photos.map(photo)
        try await vault.transaction { state in
            state.inbox = inbox
            state.videos[id] = videos[0]
            state.videoInbox[id] = VideoReceive(sender: friend, generation: UUID(), owner: me, deliveryID: id, envelope: envelope,
                                                descriptor: videos[1])
            state.videoOutbox[id] = VideoSend(
                sender: me, messageID: id, expiresAt: 2_000_000, copies: [.init(peer: friend, deliveryID: id, descriptor: videos[2])],
                generations: [:], policy: nil, needs: nil, deadline: 2_000_000, progress: GroupProgress(recipients: [:]))
            state.stories[id] = Story(asset: id, author: friend.id, message: id, issuedAt: 1_000_000, expiresAt: 2_000_000,
                                      manifest: manifest, key: story, content: StoryContent(media: .photo, preview: Data([1])))
        }
        for key in photos + [video, waiting, sent, story] { XCTAssertTrue(try holds(key, in: log)) }
        await vault.cutLogNow()
        for key in photos + [video, waiting, sent, story] { XCTAssertTrue(try holds(key, in: file)) }

        func checkGone(_ key: Data, _ name: String, line: UInt = #line) throws {
            XCTAssertEqual(try size(log), 0, name, line: line)
            XCTAssertFalse(try holds(key, in: file), name, line: line)
        }
        // The sessions are written again with every message, so the rows around the keys move.
        for (index, key) in photos.dropLast().enumerated() {
            let size = 500 + index % 7 * 9_000
            try await vault.transaction { state in
                state.inbox.removeAll { $0.snap.key == key }
                state.friendRequestName = String(repeating: "a", count: size)
            }
            try checkGone(key, "photo \(index)")
        }
        try await vault.transaction { $0.videos[id] = nil }
        try checkGone(video, "video")
        try await vault.transaction { $0.videoInbox[id]?.descriptor = nil }
        try checkGone(waiting, "video that is still coming")
        try await vault.transaction { $0.videoOutbox[id] = nil }
        try checkGone(sent, "video on its way")
        try await vault.transaction { $0.stories[id] = nil }
        try checkGone(story, "story")
        XCTAssertTrue(try holds(XCTUnwrap(photos.last), in: file), "The one that is left")
    }

    private func waitForCut() async throws -> Bool {
        for _ in 0..<30 {
            if try size(log) == 0 { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// The app can end between storing that a key is spent and cutting it from the log.
    func testOpeningCutsASpentKeyFromTheLog() async throws {
        let vault = try Vault(namespace: namespace), key = random(32), photo = try photo(key)
        try await vault.transaction { $0.inbox = [photo] }
        let isCut = try await waitForCut()
        XCTAssertTrue(isCut)
        // Another connection writes the row again, and then deletes it. It is open until the end, because closing the last
        // one cuts the log.
        let stored = try StoredVault(namespace), rows = try stored.rows()
        let (table, row) = try XCTUnwrap(rows.flatMap { table, rows in rows.map { (table, $0) } }.first { _, row in
            if case .blob(let value) = row[1] { value.range(of: key) != nil } else { false }
        })
        for isSpent in [false, true] {
            try stored.database.write { access in
                try access.run("DELETE FROM \(table) WHERE key = ?", [row[0]])
                if !isSpent { try access.run("INSERT INTO \(table) (key, value) VALUES (?, ?)", row) }
            }
        }
        XCTAssertTrue(try holds(key, in: log))
        let opened = try Vault(namespace: namespace)
        XCTAssertEqual(try size(log), 0)
        XCTAssertFalse(try holds(key, in: file))
        let inbox = try await opened.inspect { state, _ in state.inbox.count }
        XCTAssertEqual(inbox, 0)
        withExtendedLifetime(stored) {}
    }

    func testOtherWritesCutTheLogAfterTheBurst() async throws {
        let vault = try Vault(namespace: namespace)
        for index in 0..<5 { try await vault.transaction { $0.friendRequestName = "\(index)" } }
        XCTAssertGreaterThan(try size(log), 0)
        let isCut = try await waitForCut()
        XCTAssertTrue(isCut)
    }

    /// Another process reads until `release`, and so needs the log.
    private func read(until release: DispatchSemaphore) async throws -> Task<Void, any Error> {
        let reader = try StoredVault(namespace).database
        let (reading, started) = AsyncStream<Void>.makeStream()
        let read = Task.detached {
            try reader.read { access in
                _ = try access.rows("SELECT value FROM meta")
                started.yield()
                release.wait()
            }
        }
        var iterator = reading.makeAsyncIterator()
        _ = await iterator.next()
        return read
    }

    /// Nothing waits for a reader. The cut that it stopped is tried again, though nothing else is written.
    func testACutThatAReaderStopsIsTriedAgain() async throws {
        let vault = try Vault(namespace: namespace), key = random(32), photo = try photo(key)
        try await vault.transaction { $0.inbox = [photo] }
        // Its own cut is over, so that only a new try can be the one that works.
        let isStored = try await waitForCut()
        XCTAssertTrue(isStored)
        let release = DispatchSemaphore(value: 0), read = try await read(until: release)
        let time = try await ContinuousClock().measure { try await vault.transaction { $0.inbox = [] } }
        XCTAssertLessThan(time, .seconds(1))
        XCTAssertGreaterThan(try size(log), 0)
        release.signal()
        try await read.value
        let isCut = try await waitForCut()
        XCTAssertTrue(isCut)
        XCTAssertFalse(try holds(key, in: file))
    }

    func testAReaderThatStaysLeavesTheCutToTheNextWrite() async throws {
        let vault = try Vault(namespace: namespace), key = random(32), photo = try photo(key)
        try await vault.transaction { $0.inbox = [photo] }
        // Its own cut is over, so that only a new try can be the one that works.
        let isStored = try await waitForCut()
        XCTAssertTrue(isStored)
        let release = DispatchSemaphore(value: 0), read = try await read(until: release)
        try await vault.transaction { $0.inbox = [] }
        let isCutTooSoon = try await waitForCut()
        XCTAssertFalse(isCutTooSoon)
        release.signal()
        try await read.value
        XCTAssertGreaterThan(try size(log), 0)
        try await vault.transaction { $0.friendRequestName = "After" }
        XCTAssertEqual(try size(log), 0)
        XCTAssertFalse(try holds(key, in: file))
    }

    /// Every write of a burst puts the next try off. A cut that is owed doesn't wait for the end of the burst.
    func testACutThatIsOwedIsNotPutOffByABurst() async throws {
        let vault = try Vault(namespace: namespace), key = random(32), photo = try photo(key)
        try await vault.transaction { $0.inbox = [photo] }
        let isStored = try await waitForCut()
        XCTAssertTrue(isStored)
        let release = DispatchSemaphore(value: 0), read = try await read(until: release)
        try await vault.transaction { $0.inbox = [] }
        try await vault.transaction { $0.friendRequestName = "During" }
        XCTAssertGreaterThan(try size(log), 0)
        release.signal()
        try await read.value
        try await vault.transaction { $0.friendRequestName = "After" }
        XCTAssertEqual(try size(log), 0)
        XCTAssertFalse(try holds(key, in: file))
        // Nothing is owed any more, so the next one waits.
        try await vault.transaction { $0.friendRequestName = "Later" }
        XCTAssertGreaterThan(try size(log), 0)
    }

    /// iOS ends an app that is suspended during a cut. So none may come after this, though a commit had one planned.
    func testCuttingNowLeavesNoCutForLater() async throws {
        let vault = try Vault(namespace: namespace)
        try await vault.transaction { $0.friendRequestName = "Before" }
        var isCut = await vault.cutLogNow()
        XCTAssertTrue(isCut)
        XCTAssertEqual(try size(log), 0)
        // This vault doesn't hear of what is written now, so only a planned cut could take it from the log.
        let stored = try StoredVault(namespace), before = try await vault.inspect { state, _ in state }
        var after = before
        after.friendRequestName = "From elsewhere"
        try stored.store(after, over: before)
        var isCutLater = try await waitForCut()
        XCTAssertFalse(isCutLater)

        let release = DispatchSemaphore(value: 0), read = try await read(until: release)
        isCut = await vault.cutLogNow()
        XCTAssertFalse(isCut, "Another process is reading")
        release.signal()
        try await read.value
        isCutLater = try await waitForCut()
        XCTAssertFalse(isCutLater, "The caller decides whether to try again")
        isCut = await vault.cutLogNow()
        XCTAssertTrue(isCut)
        XCTAssertEqual(try size(log), 0)
    }

    /// A commit can come just as the cut of the one before it begins, too late to call that off.
    func testCuttingNowWaitsForACutThatTheNextCommitCouldNotStop() async throws {
        let pauses = Mutex(0), (begins, begin) = AsyncStream<Void>.makeStream()
        let vault = try Vault(location: .namespace(namespace), moving: nil, pauseBeforeCut: {
            // The time of the first one is over, but it gets no turn until later.
            guard pauses.withLock({ count in count += 1; return count }) == 1 else { return try await Task.sleep(for: .seconds(60)) }
            await Task.detached { for await _ in begins { break } }.value
        })
        try await vault.transaction { $0.friendRequestName = "Before" }
        for _ in 0..<300 where pauses.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pauses.withLock { $0 }, 1)
        try await vault.transaction { $0.friendRequestName = "After" }
        let isDone = Mutex(false)
        let cutting = Task {
            let isCut = await vault.cutLogNow()
            isDone.withLock { $0 = true }
            return isCut
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(isDone.withLock { $0 }, "A cut can still come")
        begin.yield()
        let isCut = await cutting.value
        XCTAssertTrue(isCut)
        XCTAssertEqual(try size(log), 0)
    }

    /// The app was left. A notice from the extension, or whoever comes late, must not make this process open the store.
    func testAVaultAtRestLeavesTheStoreAloneUntilItIsWoken() async throws {
        let vault = try Vault(namespace: namespace), other = try Vault(location: .namespace(namespace), recovers: false)
        try await vault.transaction { $0.friendRequestName = "Before" }
        let heard = Mutex(0), changes = vault.changes()
        let listening = Task { for await _ in changes { heard.withLock { $0 += 1 } } }
        defer { listening.cancel() }
        vault.rest()
        // The other one hears of the commit too. While it reads, there is no cut, and an app that was left tries again.
        var isCut = false
        for _ in 0..<100 where !isCut {
            isCut = await vault.cutLogNow()
            if !isCut { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(isCut)
        try await other.transaction { $0.friendRequestName = "From the extension" }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(heard.withLock { $0 }, 0)
        for body in [{ try await vault.transaction { $0.friendRequestName = "Late" } },
                     { try await vault.inspect { _, _ in } },
                     { try await vault.readElsewhere() }] as [() async throws -> Void] {
            do {
                try await body()
                XCTFail("It is at rest")
            } catch is CancellationError {}
        }
        let stored = try await other.inspect { state, _ in state.friendRequestName }
        XCTAssertEqual(stored, "From the extension")

        vault.wake()
        let isNew = try await vault.readElsewhere()
        XCTAssertTrue(isNew)
        for _ in 0..<300 where heard.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(heard.withLock { $0 }, 1)
        let read = try await vault.inspect { state, _ in state.friendRequestName }
        XCTAssertEqual(read, "From the extension")
    }

    /// The extension is done. It can be suspended at once, whoever in it still has the vault.
    func testAClosedVaultHoldsNothing() async throws {
        let vault = try Vault(location: .namespace(namespace), moving: nil)
        try await vault.transaction { $0.friendRequestName = "Before" }
        await vault.cutLogNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
        await vault.close()
        // They go with the last one who has the database open.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["store.sqlite"])
        for body in [{ try await vault.transaction { $0.friendRequestName = "Late" } },
                     { try await vault.inspect { _, _ in } },
                     { try await vault.readElsewhere() }] as [() async throws -> Void] {
            do {
                try await body()
                XCTFail("It is closed")
            } catch is CancellationError {}
        }
        await vault.cutLogNow()
        await vault.close()
        let other = try Vault(location: .namespace(namespace), recovers: false)
        let stored = try await other.inspect { state, _ in state.friendRequestName }
        XCTAssertEqual(stored, "Before")
    }
}
