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
    private var snapshot: URL { directory.appending(path: "snapshot") }

    private func deleteKey() -> OSStatus {
        SecItemDelete([kSecClass: kSecClassGenericPassword,
                       kSecAttrService: "Mirage.Vault",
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
        let initial = try Data(contentsOf: snapshot)
        try files.moveItem(at: directory, to: staged)
        _ = try Vault(namespace: namespace)
        XCTAssertEqual(try Data(contentsOf: snapshot), initial)
        XCTAssertFalse(files.fileExists(atPath: staged.path))
        try checkProtection(directory)
        try checkProtection(snapshot)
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
            let staged = staging.appending(path: "snapshot")
            switch damage {
            case "missing": try files.removeItem(at: staged)
            case "another key":
                let sealed = try AES.GCM.seal(Data([1]), using: SymmetricKey(size: .bits256))
                try XCTUnwrap(sealed.combined).write(to: staged)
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

    /// A passcode removed and set again leaves files that nothing can open.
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
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["snapshot"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        try checkProtection(directory)
        try checkProtection(snapshot)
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
            if removed { try files.removeItem(at: snapshot) }

            let name = try await name(in: Vault(namespace: namespace))
            XCTAssertNil(name)
            XCTAssertEqual(try storedKey(), key)
            XCTAssertFalse(files.fileExists(atPath: staging.path))
            try deleteFiles()
            XCTAssertEqual(deleteKey(), errSecSuccess)
        }
    }

    /// Without a passcode there is no place for a key. A locked iPhone gives none, and takes none.
    func testNothingIsReplacedUntilTheKeychainTakesANewKey() async throws {
        let account = namespace.uuidString
        let first = try Vault(namespace: namespace)
        try await first.transaction { $0.friendRequestName = "Before" }
        let bytes = try Data(contentsOf: snapshot)
        let key = try storedKey()

        // The Keychain finds nothing, though the key is there. It refuses a second one in its place.
        XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: DeviceKey(account: account, copy: { _, _ in errSecItemNotFound })))
        XCTAssertEqual(try Data(contentsOf: snapshot), bytes)
        XCTAssertEqual(try storedKey(), key)
        let kept = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(kept, "Before")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))

        XCTAssertEqual(deleteKey(), errSecSuccess)
        for status in [errSecNotAvailable, errSecInteractionNotAllowed] {
            XCTAssertThrowsError(try Vault(namespace: namespace, deviceKey: DeviceKey(account: account, add: { _ in status })))
            XCTAssertEqual(try Data(contentsOf: snapshot), bytes)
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

    func testFailedFirstWriteCanBeRetried() throws {
        XCTAssertThrowsError(try Vault(namespace: namespace, replace: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }))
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
        let failing = try Vault(namespace: namespace, replace: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        do {
            try await failing.transaction { $0.records = SignalRecords() }
            XCTFail("Disk full should abort the transaction")
        } catch CocoaError.fileWriteOutOfSpace {}
        let restarted = try Vault(namespace: namespace)
        let reloaded = try await restarted.transaction { try Projection($0) }
        XCTAssertEqual(reloaded.records, before.records)
    }

    private func checkProtection(_ url: URL) throws {
        let resourceValues = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let protection = attributes[.protectionKey] as? FileProtectionType
        XCTAssertEqual(protection, FileProtectionType.complete)
        #endif
    }

    func testProtection() async throws {
        // The simulator omits NSFileProtectionKey, so also inspect each actual write.
        let vault = try Vault(namespace: namespace, writeFile: { bytes, url, options in
            XCTAssertTrue(options.contains(.completeFileProtection))
            try bytes.write(to: url, options: options)
        })
        var item: CFTypeRef?
        let query = [kSecClass: kSecClassGenericPassword,
                     kSecAttrService: "Mirage.Vault",
                     kSecAttrAccount: namespace.uuidString,
                     kSecReturnAttributes: true] as CFDictionary
        XCTAssertEqual(SecItemCopyMatching(query, &item), errSecSuccess)
        let attributes = try XCTUnwrap(item as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String)
        try checkProtection(directory)
        try checkProtection(snapshot)
        let knownKeyBytes = try await vault.transaction { state in
            let engine = SignalEngine(id: UUID(), records: state.records, pins: [:])
            _ = try engine.bootstrap()
            state.records = try engine.records()
            struct Identity: Decodable { let identity: Data }
            let serialized = try PropertyListEncoder().encode(state.records)
            return try PropertyListDecoder().decode(Identity.self, from: serialized).identity
        }
        try checkProtection(snapshot)
        let rawVault = try Data(contentsOf: snapshot)
        XCTAssertNil(rawVault.range(of: knownKeyBytes))
        let id = UUID()
        try await vault.stage(Data([1]), id: id)
        try checkProtection(directory.appending(path: id.uuidString))
        try await vault.transaction { $0.attachmentIDs = [id] }
        try checkProtection(snapshot)
        XCTAssertNotEqual(try Data(contentsOf: snapshot).prefix(12), rawVault.prefix(12))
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

    func testMissingKeyStopsAnOpenVault() async throws {
        let vault = try Vault(namespace: namespace)
        XCTAssertEqual(deleteKey(), errSecSuccess)
        do {
            try await vault.transaction { _ in }
            XCTFail("Used cached key")
        } catch {}
        XCTAssertEqual(deleteKey(), errSecItemNotFound)
    }

    // MARK: What stays opened

    /// Counts what a vault writes.
    private final class Written: Sendable {
        private let sizes = Mutex<[Int]>([])
        var bytes: Int { sizes.withLock { $0.reduce(0, +) } }
        var files: Int { sizes.withLock { $0.count } }

        func vault(_ namespace: UUID) throws -> Vault {
            try Vault(namespace: namespace, writeFile: { [self] data, url, options in
                sizes.withLock { $0.append(data.count) }
                try data.write(to: url, options: options)
            })
        }
    }

    private func modified() throws -> [Int] {
        var info = stat()
        guard stat(snapshot.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        return [Int(info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
    }

    func testATransactionThatChangesNothingWritesNothing() async throws {
        let written = Written(), vault = try written.vault(namespace)
        try await vault.transaction { $0.friendRequestName = "Before" }
        let files = written.files, before = try modified()
        try await vault.transaction { _ in }
        // The same value, and a collection that was made again.
        try await vault.transaction { state in
            state.friendRequestName = "Before"
            state.receipts = state.receipts.filter { $0.value > 0 }
        }
        XCTAssertEqual(try modified(), before)
        XCTAssertEqual(written.files, files)
        // The first change since is written.
        try await vault.transaction { $0.friendRequestName = "After" }
        XCTAssertNotEqual(try modified(), before)
        let reopened = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(reopened, "After")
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

    /// The same file, as large as before and with the same time. Only this process knows that it was written.
    func testAWriteThatTheFileDoesNotShowIsSeen() async throws {
        let first = try Vault(namespace: namespace)
        try await first.transaction { $0.friendRequestName = "One" }
        let before = try modified()
        let second = try Vault(namespace: namespace, replace: { source, target in
            var info = stat()
            guard stat(target.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            let file = try FileHandle(forWritingTo: target)
            defer { try? file.close() }
            try file.write(contentsOf: Data(contentsOf: source))
            guard futimens(file.fileDescriptor, [info.st_atimespec, info.st_mtimespec]) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        try await second.transaction { $0.friendRequestName = "Two" }
        XCTAssertEqual(try modified(), before)
        let seen = try await name(in: first)
        XCTAssertEqual(seen, "Two")
    }

    func testATransactionThatThrowsChangesNothing() async throws {
        let failing = Mutex(false)
        let vault = try Vault(namespace: namespace, replace: { source, target in
            if failing.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            guard rename(source.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        try await vault.transaction { $0.friendRequestName = "Before" }
        let before = try modified()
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
        XCTAssertEqual(try modified(), before)
        failing.withLock { $0 = false }
        try await vault.transaction { $0.friendRequestName = ($0.friendRequestName ?? "") + "+" }
        let after = try await name(in: Vault(namespace: namespace))
        XCTAssertEqual(after, "Before+")
    }

    func testWhatIsOpenedNeverOutlivesItsKey() async throws {
        let answer = Mutex<OSStatus?>(nil)
        let vault = try Vault(namespace: namespace, deviceKey: DeviceKey(account: namespace.uuidString, copy: { query, item in
            answer.withLock { $0 } ?? SecItemCopyMatching(query, item)
        }))
        try await vault.transaction { $0.friendRequestName = "Before" }
        func refuses(_ why: String) async {
            do {
                _ = try await name(in: vault)
                XCTFail("Read without its key: \(why)")
            } catch {}
            do {
                try await vault.transaction { _ in }
                XCTFail("Went on without its key: \(why)")
            } catch {}
            XCTAssertFalse(vault.isOpened, why)
        }
        let opened = try await name(in: vault)
        XCTAssertEqual(opened, "Before")
        XCTAssertTrue(vault.isOpened)
        // A locked iPhone.
        answer.withLock { $0 = errSecInteractionNotAllowed }
        await refuses("locked")
        answer.withLock { $0 = nil }
        let unlocked = try await name(in: vault)
        XCTAssertEqual(unlocked, "Before")
        // The passcode was removed, and with it the key. Another key doesn't open the file either.
        XCTAssertEqual(deleteKey(), errSecSuccess)
        await refuses("gone")
        try DeviceKey(account: namespace.uuidString).create(SymmetricKey(size: .bits256))
        await refuses("another key")
    }

    /// In the background the iPhone can lock at any time, and nothing runs then to forget it.
    func testNothingStaysOpenedInTheBackground() async throws {
        let vault = try Vault(namespace: namespace)
        try await vault.transaction { $0.friendRequestName = "Before" }
        XCTAssertTrue(vault.isOpened)
        vault.setActive(false)
        XCTAssertFalse(vault.isOpened)
        // A save to the camera roll ends there.
        let name = try await name(in: vault)
        XCTAssertEqual(name, "Before")
        try await vault.transaction { $0.friendRequestName = "After" }
        XCTAssertFalse(vault.isOpened)
        vault.setActive(true)
        let after = try await self.name(in: vault)
        XCTAssertEqual(after, "After")
        XCTAssertTrue(vault.isOpened)

        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.notConnectedToInternet) }
        let session = Session(vault: vault, relay: relay, camera: Camera())
        session.active = true
        await session.refresh()
        XCTAssertTrue(vault.isOpened)
        session.leave()
        XCTAssertFalse(vault.isOpened)
        await session.refresh()
        XCTAssertFalse(vault.isOpened)
        session.setActive(true)
        await session.refresh()
        XCTAssertTrue(vault.isOpened)
        session.leave()
    }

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
        try deleteFiles()
        let third = try Vault(namespace: namespace)
        for vault in [first, second, third] {
            let seen = try await vault.inspect { state, _ in state.account }
            XCTAssertNil(seen)
        }
    }

    /// Prints how long 100 reads, 100 transactions and a refresh take. Nothing changed, so nothing is written.
    func testALargeVaultThatNothingChanges() async throws {
        let written = Written(), vault = try written.vault(namespace)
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
            let start = written.bytes
            let time = try await ContinuousClock().measure { for _ in 0..<times { try await work() } }
            let bytes = written.bytes - start
            measured.append("\(times) \(what): \(time.formatted(.units(allowed: [.milliseconds]))), \(bytes) bytes written")
            return bytes
        }
        _ = try await measure("reads", times: 100) { _ = try await vault.inspect { state, _ in state.history.count } }
        let unchanged = try await measure("transactions", times: 100) { try await vault.transaction { _ in } }
        let refreshes = try await measure("refreshes", times: 10) { await session.refresh() }
        print("VAULT", measured.joined(separator: "; "))
        XCTAssertEqual(unchanged, 0)
        XCTAssertEqual(refreshes, 0)
    }

    func testCorruptOrMissingSnapshotStopsRecovery() throws {
        _ = try Vault(namespace: namespace)
        let key = try storedKey()
        var bytes = try Data(contentsOf: snapshot)
        bytes[0] ^= 1
        try bytes.write(to: snapshot)
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertEqual(try Data(contentsOf: snapshot), bytes)
        try FileManager.default.removeItem(at: snapshot)
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(try storedKey(), key)
    }
}
