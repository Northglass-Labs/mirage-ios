import Security
import SignalKit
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
        try files.moveItem(at: directory, to: staged)
        try files.removeItem(at: staged.appending(path: "snapshot"))
        XCTAssertThrowsError(try Vault(namespace: namespace))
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

    func testMissingKeyStopsOpenVaultAndRecovery() async throws {
        let vault = try Vault(namespace: namespace)
        XCTAssertEqual(deleteKey(), errSecSuccess)
        do {
            try await vault.transaction { _ in }
            XCTFail("Used cached key")
        } catch {}
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertEqual(deleteKey(), errSecItemNotFound)
    }

    func testCorruptOrMissingSnapshotStopsRecovery() throws {
        _ = try Vault(namespace: namespace)
        var bytes = try Data(contentsOf: snapshot)
        bytes[0] ^= 1
        try bytes.write(to: snapshot)
        XCTAssertThrowsError(try Vault(namespace: namespace))
        try FileManager.default.removeItem(at: snapshot)
        XCTAssertThrowsError(try Vault(namespace: namespace))
    }
}
