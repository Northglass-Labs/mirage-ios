import SignalKit
import UIKit
import XCTest
@testable import Mirage

/// A photo in a direct chat whose picture goes from the relay straight into its file, as the notification extension takes
/// it. The app still takes the picture and its packet in one reply, and both ways have to end the same.
@MainActor
final class PictureFileTests: XCTestCase {
    private let namespaces = (0..<5).map { _ in UUID() }
    private let mail = GroupMailbox()

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
        }
    }

    /// A photo that waits on the relay, and the phone it is for.
    private struct Waiting: Sendable {
        let sender: GroupPhone
        let phone: GroupPhone
        let photo: SealedPhoto
        /// As the relay gives it without the picture.
        let envelope: Envelope
        /// The phone's state before the photo.
        let before: LocalState
    }

    private func photo(_ color: UIColor = .black) throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).jpegData(withCompressionQuality: 1) {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        })
    }

    private func waiting() async throws -> Waiting {
        let (sender, phone, _, _) = try await mail.phones(Array(namespaces.prefix(4)))
        // Opening the first message of a session makes new keys, and they differ each time. The photo is the second.
        _ = try await sender.exchange.sendText("Before", to: phone.id, expectedPolicy: .initial)
        try await sender.sync()
        try await phone.sync()
        let photo = try photo(.orange)
        let delivery = try await sender.exchange.send(photo, to: phone.id, seconds: nil, retention: .replay)
        try await sender.sync()
        struct WithoutPicture: Encodable { let deliveryID: String, content: Bool }
        let envelope = try await relay(of: phone).post(.fetch, WithoutPicture(deliveryID: delivery.relayID, content: false), as: Envelope.self)
        XCTAssertNil(envelope.ciphertext)
        XCTAssertNotNil(envelope.attachmentID)
        return Waiting(sender: sender, phone: phone, photo: photo, envelope: envelope, before: try await phone.state())
    }

    /// The relay of this phone. `answer` is what it says when it is asked for a picture, if not the right one.
    private func relay(of phone: GroupPhone, answer: (@Sendable () throws -> (Int, Data))? = nil) async throws -> Relay {
        try await Relay(base: phone.relay.base) { [mail] request in
            if let answer, request.url?.lastPathComponent == Route.fetchContent.rawValue { return try answer() }
            return try await mail.respond(request)
        }.authenticated(phone.state().enrolled())
    }

    /// The picture goes into its file first, and only then does the store hear of it.
    private func receive(_ waiting: Waiting, in vault: Vault? = nil, as asset: UUID, now: Int64,
                         answer: (@Sendable () throws -> (Int, Data))? = nil) async throws -> Exchange.Action {
        let relay = try await relay(of: waiting.phone, answer: answer), vault = vault ?? waiting.phone.vault
        let file = try vault.arrivingFile()
        let picture = try await relay.download(.fetchContent, ["deliveryID": waiting.envelope.deliveryID], to: file,
                                               limit: PhotoCodec.maximumCiphertextBytes)
        return try await vault.transaction(adopting: file, id: asset) {
            try $0.take(waiting.envelope, picture: picture, as: asset, now: now)
        }
    }

    /// As the app does it, in another vault that starts from the same state.
    private func receiveWhole(_ waiting: Waiting, bytes: Data, as asset: UUID, now: Int64) async throws -> (Vault, Exchange.Action) {
        let twin = try Vault(namespace: namespaces[4]), before = waiting.before, whole = waiting.envelope.carrying(bytes)
        try await twin.transaction { $0 = before }
        let action = try await twin.transaction(staging: bytes, id: asset) {
            try $0.take(whole, picture: nil, as: asset, now: now)
        }
        return (twin, action)
    }

    private func differences(_ first: Vault, _ second: Vault) async throws -> [String] {
        let one = try await first.inspect { state, _ in state }, other = try await second.inspect { state, _ in state }
        return LocalState.places.filter { $0.differs(one, other) }.map(\.name)
    }

    private func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Every file of a store, in all of its folders.
    private func files(of vault: UUID) throws -> Set<String> {
        let folder = StoreLocation.namespace(vault).directory
        return Set(try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter {
            try FileManager.default.attributesOfItem(atPath: folder.appending(path: $0).path)[.type] as? FileAttributeType != .typeDirectory
        })
    }

    /// The database, its log and the log's index.
    private let databaseFiles: Set<String> = ["store.sqlite", "store.sqlite-wal", "store.sqlite-shm"]

    private func pixels(_ image: CGImage) throws -> Data { try XCTUnwrap(image.dataProvider?.data) as Data }

    // MARK: Receiving

    func testAPictureThroughItsFileIsTheSamePhoto() async throws {
        let waiting = try await waiting(), (phone, asset, now) = (waiting.phone, UUID(), now())
        var changes = phone.vault.changes().makeAsyncIterator()
        let action = try await receive(waiting, as: asset, now: now)
        XCTAssertEqual(action, .acknowledge)
        let (twin, whole) = try await receiveWhole(waiting, bytes: waiting.photo.ciphertext, as: asset, now: now)
        XCTAssertEqual(whole, .acknowledge)
        let different = try await differences(phone.vault, twin)
        XCTAssertEqual(different, [])
        let state = try await phone.state()
        XCTAssertEqual(state.inbox.map(\.assetID), [asset])
        XCTAssertEqual(state.attachmentIDs, [asset])
        XCTAssertNotEqual(state.records, waiting.before.records)
        let stored = try await phone.vault.read(asset)
        XCTAssertTrue(stored == waiting.photo.ciphertext)
        XCTAssertEqual(try files(of: phone.namespace), databaseFiles.union([asset.uuidString]))
        // Whoever follows the store hears of it as of any other photo.
        let change = await changes.next()
        XCTAssertEqual(change, StoreChange(chats: [.direct(waiting.sender.id)], unread: true))

        let first = try await Viewer(vault: phone.vault).open(asset, now: Date())
        let second = try await Viewer(vault: twin).open(asset, now: Date())
        for shown in [first, second] { XCTAssertTrue(try pixels(shown) == pixels(PhotoCodec.render(waiting.photo))) }
    }

    func testAnOpenedSnapLeavesNoFile() async throws {
        let waiting = try await waiting(), (phone, asset) = (waiting.phone, UUID())
        _ = try phone.vault.videoFiles
        _ = try await receive(waiting, as: asset, now: now())
        let viewer = Viewer(vault: phone.vault)
        _ = try await viewer.open(asset, now: Date())
        XCTAssertEqual(try files(of: phone.namespace), databaseFiles)
        viewer.dismiss()
        _ = try viewer.replay(asset)
        viewer.leaveConversation()
        let state = try await phone.state()
        XCTAssertTrue(state.inbox.isEmpty && state.attachmentIDs.isEmpty)
        XCTAssertNotNil(state.history[asset]?.seenAt)
        XCTAssertEqual(try files(of: phone.namespace), databaseFiles)
        let folder = StoreLocation.namespace(phone.namespace).directory
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), databaseFiles.union(["videos"]))
        // Its key went with it, from the log too.
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "store.sqlite-wal")).count, 0)
    }

    func testAPictureWithAnotherDigestStoresNothing() async throws {
        let waiting = try await waiting(), (phone, asset, now) = (waiting.phone, UUID(), now())
        let other = try photo(.blue).ciphertext
        let action = try await receive(waiting, as: asset, now: now) { (200, other) }
        XCTAssertEqual(action, .skip)
        let (twin, whole) = try await receiveWhole(waiting, bytes: other, as: asset, now: now)
        XCTAssertEqual(whole, .skip)
        let different = try await differences(phone.vault, twin)
        XCTAssertEqual(different, [])
        let state = try await phone.state()
        XCTAssertTrue(state.inbox.isEmpty && state.attachmentIDs.isEmpty)
        XCTAssertEqual(state.history, waiting.before.history)
        // Signal opens a packet once, so this has to be as if nobody had tried.
        XCTAssertEqual(state.records, waiting.before.records)
        XCTAssertEqual(try files(of: phone.namespace), databaseFiles)
        // The relay may have the right one by then.
        try await phone.sync(now: Date() + 61)
        let after = try await phone.state()
        XCTAssertEqual(after.inbox.count, 1)
    }

    /// The packet stays unopened until the last byte is here, so a delivery whose picture can't be had now is as good as before.
    func testAPictureThatDoesNotComeLeavesTheDeliveryAsItWas() async throws {
        let waiting = try await waiting(), phone = waiting.phone
        func isInvalid(_ error: Error) -> Bool { if case Relay.Failure.invalidResponse = error { true } else { false } }
        // The relay can have deleted it since it gave the envelope: it expired, or the app took it.
        func isGone(_ error: Error) -> Bool { if case Relay.Failure.status(404) = error { true } else { false } }
        func isLost(_ error: Error) -> Bool { (error as? URLError)?.code == .networkConnectionLost }
        let faults: [(String, @Sendable () throws -> (Int, Data), (Error) -> Bool)] = [
            ("too long", { (200, Data(count: PhotoCodec.maximumCiphertextBytes + 1)) }, isInvalid),
            ("gone", { (404, Data()) }, isGone),
            ("lost", { throw URLError(.networkConnectionLost) }, isLost)
        ]
        for (name, answer, isExpected) in faults {
            do {
                _ = try await receive(waiting, as: UUID(), now: now(), answer: answer)
                XCTFail("Went on: \(name)")
            } catch { XCTAssertTrue(isExpected(error), "\(name): \(error)") }
            XCTAssertEqual(try files(of: phone.namespace), databaseFiles, name)
            let after = try await phone.state()
            XCTAssertTrue(after == waiting.before, name)
        }
        try await phone.sync()
        let state = try await phone.state()
        XCTAssertEqual(state.inbox.count, 1)
        let left = await mail.waiting(for: phone.id)
        XCTAssertEqual(left, 0)
    }

    func testOnlyThePictureOfThePacketFits() throws {
        let photo = try photo(), me = UUID(), friend = UUID()
        let right = PictureDigest(sha256: photo.digest, count: photo.ciphertext.count)
        let snap = try Snap(senderID: friend, recipientID: me, issuedAt: 1_000, digest: photo.digest, key: photo.key)
        func envelope(_ attachment: UUID, _ bytes: Data? = nil) -> Envelope {
            Envelope(deliveryID: snap.messageID.relayID, recipient: me.relayID, expiresAt: snap.expiresAt, kind: 2, packet: Data([1]),
                     attachmentID: attachment.relayID, ciphertext: bytes, sender: friend.relayID)
        }
        let alone = envelope(snap.attachmentID)
        XCTAssertTrue(snap.fits(alone, picture: right))
        XCTAssertFalse(snap.fits(alone))
        XCTAssertFalse(snap.fits(envelope(UUID()), picture: right))
        XCTAssertFalse(snap.fits(alone, picture: PictureDigest(sha256: Data(count: 32), count: right.count)))
        // No photo has these sizes.
        for count in [28, PhotoCodec.maximumCiphertextBytes + 1] {
            XCTAssertFalse(snap.fits(alone, picture: PictureDigest(sha256: photo.digest, count: count)))
        }
        // Two pictures, and nothing says which one counts.
        XCTAssertFalse(snap.fits(envelope(snap.attachmentID, photo.ciphertext), picture: right))
        XCTAssertTrue(snap.fits(envelope(snap.attachmentID, photo.ciphertext)))
    }

    // MARK: The file

    private func filled(_ vault: Vault, with bytes: Data = Data([1])) throws -> URL {
        let file = try vault.arrivingFile(), handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: bytes)
        try handle.close()
        return file
    }

    func testAFileStaysOnlyWithWhatRefersToIt() async throws {
        let namespace = namespaces[0], vault = try Vault(namespace: namespace), kept = UUID(), key = Data(repeating: 7, count: 32)
        let spent = StoredPhoto(snap: try Snap(senderID: UUID(), recipientID: UUID(), issuedAt: 1_000, digest: Data(count: 32), key: key),
                                assetID: UUID())
        try await vault.transaction { $0.inbox = [spent] }
        // A key that is spent in the same step leaves the log at once, as in any other.
        try await vault.transaction(adopting: filled(vault), id: kept) { state in
            state.inbox = []
            state.attachmentIDs = [kept]
        }
        let log = StoreLocation.namespace(namespace).directory.appending(path: "store.sqlite-wal")
        XCTAssertEqual(try Data(contentsOf: log).count, 0)
        XCTAssertEqual(try files(of: namespace), databaseFiles.union([kept.uuidString]))

        // Nothing refers to it: the photo was here already, or its packet is of no use.
        try await vault.transaction(adopting: filled(vault), id: UUID()) { _ in }
        XCTAssertEqual(try files(of: namespace), databaseFiles.union([kept.uuidString]))
        do {
            let id = UUID()
            try await vault.transaction(adopting: filled(vault), id: id) { state in
                state.attachmentIDs.insert(id)
                throw CocoaError(.userCancelled)
            }
            XCTFail("Stored what failed")
        } catch CocoaError.userCancelled {}
        let failing = try Vault(location: .namespace(namespace), recovers: false, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        do {
            let id = UUID()
            try await failing.transaction(adopting: filled(failing), id: id) { _ = $0.attachmentIDs.insert(id) }
            XCTFail("Stored on a full disk")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertEqual(try files(of: namespace), databaseFiles.union([kept.uuidString]))

        // An asset never changes.
        do {
            try await vault.transaction(adopting: filled(vault, with: Data([2])), id: kept) { $0.friendRequestName = "Never" }
            XCTFail("Replaced an asset")
        } catch CocoaError.fileWriteFileExists {}
        let (bytes, state) = try await (vault.read(kept), vault.inspect { state, _ in state })
        XCTAssertEqual(bytes, Data([1]))
        XCTAssertEqual(state.attachmentIDs, [kept])
        XCTAssertNil(state.friendRequestName)
        XCTAssertEqual(try files(of: namespace), databaseFiles.union([kept.uuidString]))
    }

    /// The process that was filling it can end at any time.
    func testTheNextLaunchRemovesAFileThatWasStillArriving() async throws {
        let namespace = namespaces[0], location = StoreLocation.namespace(namespace), id = UUID()
        _ = try Vault(location: location, moving: nil)
        let other = try Vault(location: location, recovers: false), file = try filled(other)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
        XCTAssertEqual(file.deletingLastPathComponent().path, location.directory.path)
        XCTAssertNil(UUID(uuidString: file.lastPathComponent), "An asset has such a name")
        // Another process that only opens the store leaves it alone.
        _ = try Vault(location: location, recovers: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        _ = try Vault(location: location, moving: nil)
        XCTAssertEqual(try files(of: namespace), databaseFiles)
        // If it was still at work, it finds out, and the delivery comes again.
        do {
            try await other.transaction(adopting: file, id: id) { $0.attachmentIDs = [id] }
            XCTFail("Stored a photo without its picture")
        } catch is CocoaError {}
        let assets = try await other.inspect { state, _ in state.attachmentIDs }
        XCTAssertEqual(assets, [])
    }
}

private extension Envelope {
    func carrying(_ picture: Data) -> Envelope {
        Envelope(deliveryID: deliveryID, recipient: recipient, expiresAt: expiresAt, kind: kind, packet: packet,
                 attachmentID: attachmentID, ciphertext: picture, sender: sender)
    }
}

private extension LocalState {
    /// What a sync does with a photo in a direct chat, once it has fetched it.
    mutating func take(_ envelope: Envelope, picture: PictureDigest?, as asset: UUID, now: Int64) throws -> Exchange.Action {
        let peer = try XCTUnwrap(envelope.sender.flatMap(UUID.init)), delivery = try XCTUnwrap(UUID(uuidString: envelope.deliveryID))
        let card = try XCTUnwrap(contacts[peer]?.card)
        return try opening(.delivery(sender: peer, id: delivery), until: envelope.expiresAt, now: now) {
            try $0.receivePhoto(envelope, picture: picture, from: card, delivery: delivery, assetID: asset, now: now)
            return .acknowledge
        }
    }
}
