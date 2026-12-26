import CryptoKit
import SignalKit
import XCTest
@testable import Mirage

/// Two friends update from the shipped Build 14, whose store was one sealed file. Its own code stored everything
/// in Build14Vault.plist.
@MainActor
final class Build14VaultTests: OldVaultCase {
    override func setUp() async throws { try load("Build14Vault") }

    private let files = FileManager.default

    /// The whole store has moved, and nothing of the old one is left.
    private func checkMoved(_ namespace: UUID, from stored: OldVault.Phone, _ name: String, line: UInt = #line) throws {
        let folder = folder(namespace), media = stored.files.keys.filter { $0 != "snapshot" }
        let found = try files.subpathsOfDirectory(atPath: folder.path).filter { path in
            !path.hasPrefix("store.sqlite") && (path.hasSuffix(".part") || UUID(uuidString: path) != nil)
        }
        XCTAssertEqual(Set(found), Set(media), name, line: line)
        for path in media + ["store.sqlite"] {
            let file = folder.appending(path: path)
            XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, name, line: line)
            #if !targetEnvironment(simulator)
            XCTAssertEqual(try files.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType,
                           .completeUntilFirstUserAuthentication, name, line: line)
            #endif
        }
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathExtension("moving").path), name, line: line)
        XCTAssertFalse(files.fileExists(atPath: old(namespace).directory.path), name, line: line)
        XCTAssertNil(try old(namespace).key.load(), name, line: line)
    }

    func testOpeningAndSavingLosesNothing() async throws { try await checkNothingIsLost() }

    func testTheStateIsTheOneThatBuild14Stored() async throws {
        for (name, stored) in [("author", fixture.author), ("friend", fixture.friend)] {
            let namespace = try install(stored), before = try XCTUnwrap(old(namespace).load())
            let after = try await open(namespace).inspect { state, _ in state }
            XCTAssertTrue(after == before, name)
            XCTAssertEqual(try StoredVault(namespace).database.read { try $0.rows("PRAGMA auto_vacuum") }, [[.integer(2)]], "\(name) can shrink")
            try checkMoved(namespace, from: stored, name)
        }
    }

    func testQueuedSendsArrive() async throws {
        let author = try update(fixture.author), friend = try update(fixture.friend)
        let before = try await author.state()
        XCTAssertEqual(before.contacts[friend.id]?.outbox.count, 2)
        XCTAssertEqual(before.groupOutbox.count, 1)
        XCTAssertEqual(before.videoOutbox.count, 2)
        try await mail.clips.groups.restore(fixture.group)

        // What came before the update opens, and the photo opens once.
        let snap = ChatItem.Content.photo(retention: .replay, seconds: 10)
        _ = try item(.text("Received text"), in: before, group: false, outgoing: false)
        _ = try item(.text("Received group text"), in: before, group: true, outgoing: false)
        let unopened = try item(snap, in: before, group: false, outgoing: false)
        try await assertPhoto(unopened, on: author, is: [0, 0, 1], "received photo")
        let viewer = try await viewer(author, in: .direct(friend.id))
        do {
            _ = try await viewer.open(unopened.id, now: now)
            XCTFail("Opened a spent snap")
        } catch Viewer.Failure.unavailable {}
        viewer.setActive(false)
        try await assertPlays(XCTUnwrap(before.history.values.first { before.videos[$0.id] != nil && !$0.outgoing }),
                              on: author, "received video")

        try await drain(author)
        let after = try await author.state()
        XCTAssertTrue(after.contacts[friend.id]?.outbox.isEmpty == true && after.groupOutbox.isEmpty && after.videoOutbox.isEmpty)
        try await drain(friend)
        let received = try await friend.state()
        _ = try item(.text("Queued text"), in: received, group: false, outgoing: false)
        _ = try item(.text("Queued group text"), in: received, group: true, outgoing: false)
        try await assertPhoto(item(snap, in: received, group: false, outgoing: false), on: friend, is: [1, 0.5, 0], "queued photo")
        try await assertPlays(XCTUnwrap(received.history.values.first { received.videos[$0.id] != nil && !$0.outgoing }),
                              on: friend, "queued video")
        let story = try XCTUnwrap(received.stories.values.first { $0.author == author.id })
        XCTAssertNotNil(received.videoAssets[story.asset])
        let jpeg = try VideoParts.read(story.sealed, in: friend.vault.videoFiles.committed, limit: 1_000_000)
        XCTAssertNotNil(UIImage(data: jpeg))

        // The Signal sessions go on from where Build 14 left them. These are written now, whenever that is.
        for (from, to) in [(friend, author), (author, friend)] {
            let body = "After the update \(UUID())", policy = try await from.state().policy(for: to.id)
            _ = try await from.exchange.sendText(body, to: to.id, expectedPolicy: policy)
            try await from.sync()
            try await to.sync()
            _ = try await item(.text(body), in: to.state(), group: false, outgoing: false)
        }
    }

    // MARK: Interrupted

    func testAMoveStoppedAfterAnyStepEndsWholeOnTheNextLaunch() async throws {
        for step in StoreMigration.Step.allCases {
            let name = "\(step)", namespace = try install(fixture.author), before = try XCTUnwrap(old(namespace).load())
            XCTAssertThrowsError(try StoreMigration.move(old(namespace), to: .namespace(namespace),
                                                         key: DeviceKey(account: namespace.uuidString)) {
                if $0 == step { throw CancellationError() }
            }) { XCTAssertTrue($0 is CancellationError, "\(name): \($0)") }
            // The first launch ends it, and another one finds nothing more to do.
            for launch in ["next", "second"] {
                let state = try await open(namespace).inspect { state, _ in state }
                XCTAssertTrue(state == before, "\(name) \(launch)")
                try checkMoved(namespace, from: fixture.author, "\(name) \(launch)")
            }
        }
    }

    /// Whatever made the folder, it is no store without a database.
    func testAFolderWithoutADatabaseIsNoMovedStore() async throws {
        for content in [nil, "relay.lock"] {
            let namespace = try install(fixture.author), before = try XCTUnwrap(old(namespace).load())
            try files.createDirectory(at: folder(namespace), withIntermediateDirectories: true)
            if let content { try Data().write(to: folder(namespace).appending(path: content)) }
            let state = try await open(namespace).inspect { state, _ in state }
            XCTAssertTrue(state == before, content ?? "empty")
            try checkMoved(namespace, from: fixture.author, content ?? "empty")
        }
    }

    /// Nothing brings the old one back.
    func testTheOldStoreStaysUntilTheNewOneOpens() async throws {
        let namespace = try install(fixture.author), old = old(namespace), before = try XCTUnwrap(old.load())
        let key = DeviceKey(account: namespace.uuidString)
        XCTAssertThrowsError(try StoreMigration.move(old, to: .namespace(namespace), key: key) {
            if $0 == .published { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let secret = try XCTUnwrap(key.load())
        try key.delete()
        try key.create(DeviceKey.random())
        XCTAssertThrowsError(try open(namespace))
        for (path, bytes) in fixture.author.files {
            XCTAssertEqual(try? Data(contentsOf: old.directory.appending(path: path)), bytes, path)
        }
        XCTAssertNotNil(try old.key.load())
        try key.delete()
        try key.create(secret)
        let state = try await open(namespace).inspect { state, _ in state }
        XCTAssertTrue(state == before)
        try checkMoved(namespace, from: fixture.author, "opened")
    }

    /// What it is for, only a phone that loses power would show.
    func testTheNamesInAFolderCanBeSynced() throws {
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        XCTAssertThrowsError(try ProtectedFiles.sync(folder: folder))
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        XCTAssertNoThrow(try ProtectedFiles.sync(folder: folder))
    }

    func testNothingMovesWhileThePhoneIsLocked() async throws {
        let namespace = try install(fixture.author), old = old(namespace), before = try XCTUnwrap(old.load())
        let locked = LegacyStore(directory: old.directory, key: LegacyDeviceKey(account: namespace.uuidString,
                                                                               copy: { _, _ in errSecInteractionNotAllowed }))
        XCTAssertThrowsError(try Vault(location: .namespace(namespace), moving: locked))
        for (path, bytes) in fixture.author.files {
            XCTAssertEqual(try Data(contentsOf: old.directory.appending(path: path)), bytes)
        }
        XCTAssertNotNil(try old.key.load())
        XCTAssertFalse(files.fileExists(atPath: folder(namespace).path))
        XCTAssertNil(try DeviceKey(account: namespace.uuidString).load())
        let state = try await open(namespace).inspect { state, _ in state }
        XCTAssertTrue(state == before)
    }

    func testTheExtensionFindsNothingBeforeTheAppHasMoved() async throws {
        let namespace = try install(fixture.author)
        XCTAssertThrowsError(try Vault(location: .namespace(namespace), recovers: false)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        XCTAssertFalse(files.fileExists(atPath: folder(namespace).path))
        _ = try open(namespace)
        XCTAssertNoThrow(try Vault(location: .namespace(namespace), recovers: false))
    }

    /// iOS deletes Build 14's key with the passcode. Nothing can open its store then.
    func testAStoreThatLostItsKeyIsLeftBehind() async throws {
        let namespace = try install(fixture.author)
        try old(namespace).key.delete()
        let state = try await open(namespace).inspect { state, _ in state }
        XCTAssertTrue(state == LocalState())
        // It goes once there is a new one.
        _ = try open(namespace)
        XCTAssertFalse(files.fileExists(atPath: old(namespace).directory.path))
    }

    /// Better no launch than one without the chats.
    func testAStoreThatCannotBeReadIsNotReplaced() throws {
        let namespace = try install(fixture.author), snapshot = old(namespace).directory.appending(path: "snapshot")
        var bytes = try Data(contentsOf: snapshot)
        bytes[100] ^= 1
        try bytes.write(to: snapshot)
        XCTAssertThrowsError(try open(namespace))
        XCTAssertEqual(try Data(contentsOf: snapshot), bytes)
        XCTAssertNotNil(try old(namespace).key.load())
        XCTAssertFalse(files.fileExists(atPath: folder(namespace).path))
    }
}
