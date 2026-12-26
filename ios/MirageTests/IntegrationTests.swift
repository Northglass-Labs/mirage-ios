import AVFoundation
import CryptoKit
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Mirage

@MainActor
final class IntegrationTests: XCTestCase {
    private struct Fixture: Decodable {
        let endpoint: URL
        let linkOrigin: URL
    }

    private struct Client {
        let vault: Vault
        let pairing: Pairing
        let exchange: Exchange

        /// `losing` drops the relay's answer to that request, after the relay has acted on it.
        init(_ id: UUID, _ endpoint: URL, losing route: Route? = nil) throws {
            let relay = try route.map { route in
                try Relay(base: endpoint) { request in
                    let session = URLSession(configuration: .ephemeral)
                    defer { session.finishTasksAndInvalidate() }
                    let (data, response) = try await session.data(for: request)
                    guard request.url?.lastPathComponent != route.rawValue else { throw URLError(.timedOut) }
                    return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, data)
                }
            } ?? Relay(base: endpoint)
            vault = try Vault(namespace: id)
            pairing = Pairing(vault: vault, relay: relay)
            // One part each time, so that the relay can be inspected between two.
            exchange = Exchange(vault: vault, relay: relay, videoTime: .zero)
        }

        func sync() async throws {
            try await exchange.sync(now: Date())
        }

        func expectVideoDenied(_ delivery: UUID) async throws {
            let account = try await state().enrolled()
            do {
                _ = try await pairing.relay.authenticated(account).readPart(deliveryID: delivery, index: 0)
                XCTFail("Read a video outside its delivery grant")
            } catch Relay.Failure.status(let code) {
                XCTAssertEqual(code, 404)
            }
        }

        var groups: GroupService { GroupService(vault: vault, relay: pairing.relay) }

        func state() async throws -> LocalState {
            try await vault.inspect { state, _ in state }
        }

        func verify(_ peer: Client, in group: UUID? = nil) async throws {
            let me = try await state().enrolled().card
            let other = try await peer.state().enrolled().card
            let mine = try await pairing.fingerprint(for: other).number
            let theirs = try await peer.pairing.fingerprint(for: me).number
            XCTAssertTrue(mine == theirs)
            if let group {
                try await pairing.verify(other, proof: .number(theirs), in: group)
                try await peer.pairing.verify(me, proof: .number(mine), in: group)
            } else {
                try await pairing.verify(other, proof: .number(theirs))
                try await peer.pairing.verify(me, proof: .number(mine))
            }
        }

        /// This phone's own copy of an item, by the message ID that everyone who has it shares.
        func item(_ message: UUID) async throws -> ChatItem {
            let items = try await state().history.values.filter { !$0.isNotice && $0.reference?.message == message }
            XCTAssertEqual(items.count, 1)
            return try XCTUnwrap(items.first)
        }

        /// React as the person would, and return the deliveries now waiting to tell everyone else.
        func react(_ emoji: String?, to message: UUID) async throws -> [UUID] {
            let id = try await item(message).id, now = Int64(Date().timeIntervalSince1970 * 1000)
            return try await vault.transaction { state in
                try state.react(emoji, to: id, now: now)
                return (state.pendingEvents ?? [:]).values.map(\.deliveryID)
            }
        }

        func onlyPhoto() async throws -> UUID {
            let ids = try await vault.transaction { $0.inbox.map(\.id) }
            XCTAssertEqual(ids.count, 1)
            return try XCTUnwrap(ids.first)
        }
    }

    private let aliceNamespace = UUID(), bobNamespace = UUID()
    private let caseyNamespace = UUID(), drewNamespace = UUID()
    private var evidence: [Data] = []
    private var sensitive: [Data] = []
    private var photos: [SealedPhoto] = []
    // Long enough that ciphertext can't contain them by chance.
    private let directEmoji = "🧑🏽‍🚀", groupEmoji = "👩🏾‍🌾"

    private var namespaces: [UUID] { [aliceNamespace, bobNamespace, caseyNamespace, drewNamespace] }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    func testOfflineRoundTrip() async throws {
        guard let path = ProcessInfo.processInfo.environment["MIRAGE_EXCHANGE"] else {
            throw XCTSkip("Requires MIRAGE_EXCHANGE and an isolated loopback test relay with inspection support")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let file = root.appending(path: "fixture.json")
        let bytes = try XCTUnwrap(try? Data(contentsOf: file), "Missing isolated exchange fixture")
        let fixture = try XCTUnwrap(try? JSONDecoder().decode(Fixture.self, from: bytes),
                                    "Expected local Wrangler endpoint and link origin")
        try FileManager.default.removeItem(at: file)
        let endpoint = fixture.endpoint
        guard endpoint.scheme == "http", endpoint.host == "127.0.0.1", endpoint.port != nil else {
            return XCTFail("Expected local Wrangler")
        }
        try await checkDirectRoundTrip(fixture)
        try await checkGroupRoundTrip(fixture)
        try await checkSavedMedia(fixture)
        try await checkLiveConnection(fixture)
        try await exerciseFriendLink(fixture)
        try await checkGroupOffer(fixture)
        for name in ["worker.log", "debug.log", "xcode.log"] {
            let log = try Data(contentsOf: root.appending(path: name))
            XCTAssertFalse(log.isEmpty)
            evidence.append(log)
        }
        // The relay's own database and bucket files, which can also hold what it has deleted.
        let stored = try storedFiles(root.appending(path: "state"))
        let author = try await Client(aliceNamespace, endpoint).state().enrolled().card.id
        XCTAssertTrue(stored.contains { $0.range(of: Data(author.relayID.utf8)) != nil }, "Expected the relay's own records")
        evidence += stored
        for emoji in [directEmoji, groupEmoji] { hide(emoji) }
        // What a phone shows about a save, and the names inside the encrypted event.
        for text in ["saved your photo", "Saved your photo", "mirage-chat-event-v1", "savedConfirmed", "friendOffer"] { hide(text) }
        for id in namespaces {
            let device = try XCTUnwrap(DeviceKey(account: id.uuidString).load())
            sensitive.append(device.withUnsafeBytes { Data($0) })
        }
        for photo in photos {
            let box = try AES.GCM.SealedBox(combined: photo.ciphertext)
            sensitive += [photo.key, try AES.GCM.open(box, using: SymmetricKey(data: photo.key))]
        }
        // The same scan does find what the relay has to know.
        XCTAssertEqual(exposed([Data(author.relayID.utf8)]).count, 1)
        XCTAssertTrue(exposed(sensitive).isEmpty)
    }

    /// Which of these appear in what the relay kept or any log, as they are or in base64.
    private func exposed(_ values: [Data]) -> [Data] {
        values.filter { value in
            let encoded = value.base64EncodedString()
            let escaped = encoded.replacingOccurrences(of: "/", with: "\\/")
            let urlSafe = encoded.replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let patterns = [value, Data(encoded.utf8), Data(escaped.utf8), Data(urlSafe.utf8)]
            return evidence.contains { data in patterns.contains { data.range(of: $0) != nil } }
        }
    }

    /// The scan must not find this text, as it is or as JSON may write it.
    private func hide(_ text: String) {
        let escaped = text.utf16.map { $0 < 128 ? String(UnicodeScalar(UInt8($0))) : String(format: "\\u%04x", $0) }.joined()
        sensitive += Set([text, escaped]).map { Data($0.utf8) }
    }

    private func storedFiles(_ folder: URL) throws -> [Data] {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        return try files.compactMap { $0 as? URL }
            .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            .map { try Data(contentsOf: $0) }
    }

    private struct Listing: Decodable {
        struct Entry: Decodable { let sender: UUID, deliveryID: UUID, hasAttachment: Bool }
        let entries: [Entry]
    }

    /// The app's own socket against the real Worker.
    private func checkLiveConnection(_ fixture: Fixture) async throws {
        let alice = try Client(aliceNamespace, fixture.endpoint), bob = try Client(bobNamespace, fixture.endpoint)
        let stream = try await bob.exchange.live()
        let events = try XCTUnwrap(stream)
        let to = try await bob.state().enrolled().card.id
        let sender = try await alice.state()
        let policy = try XCTUnwrap(sender.contacts[to]).policy
        let heard = expectation(description: "heard of the delivery")
        let listener = Task {
            var connected = false
            for try await event in events {
                switch event {
                case .alive where !connected:
                    connected = true
                    _ = try await alice.exchange.sendText("Now", to: to, expectedPolicy: policy)
                    try await alice.sync()
                case .alive: break
                case .changed:
                    XCTAssertTrue(connected)
                    return heard.fulfill()
                }
            }
        }
        await fulfillment(of: [heard], timeout: 15)
        listener.cancel()
        try await bob.sync()
    }

    private func exerciseFriendLink(_ fixture: Fixture) async throws {
        // Casey and Drew have never verified each other, even in the group.
        let endpoint = fixture.endpoint
        let drew = try Client(drewNamespace, endpoint), casey = try Client(caseyNamespace, endpoint)
        let bob = try Client(bobNamespace, endpoint)
        let issuer = try await drew.state().enrolled().card
        let claimant = try await casey.state().enrolled().card
        let other = try await bob.state().enrolled().card
        // Alice stays away. The mark for the text sent over the live connection waits all along, and then
        // each of the others tells Alice their new username.
        let away = try await Client(aliceNamespace, endpoint).state().enrolled().card.id
        // Only link creation and preview use the HTTPS origin. Fail closed if either tries I/O.
        let local = try Relay(base: fixture.linkOrigin) { _ in throw Relay.Failure.invalidEndpoint }
        let source = Pairing(vault: drew.vault, relay: local)
        let recipient = Pairing(vault: casey.vault, relay: local)
        let forwarded = Pairing(vault: bob.vault, relay: local)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let name = "Casey \(UUID())", secondName = "Bob \(UUID())", label = "For \(UUID())"
        let issuerName = "Drew \(UUID())"
        try await drew.pairing.setUsername(issuerName)
        let url = try await source.issueLink(now: now, note: label)
        let link = try await recipient.previewLink(url, now: now)
        XCTAssertTrue(link.username == issuerName)
        let preview = try await casey.state()
        XCTAssertTrue(preview.friendOutbox.isEmpty && preview.contacts[issuer.id] == nil)
        try await casey.pairing.request(link, name: name)
        let pending = try await casey.state()
        let add = try XCTUnwrap(pending.friendOutbox.values.first)
        let sender = try XCTUnwrap(pending.contacts[issuer.id])
        XCTAssertFalse(sender.canSend)
        do {
            _ = try await casey.exchange.sendText("Too soon", to: issuer.id, expectedPolicy: .initial)
            XCTFail("A request alone granted chat access")
        } catch Pairing.Failure.notReady {}
        try await casey.sync()
        evidence += try await inspect(endpoint, packets: [add.deliveryID], marks: [away: 2])
        try await drew.sync()
        let claimed = try await drew.state()
        let request = try XCTUnwrap(claimed.pendingFriendRequests?[add.requestID])
        let reviewID = try XCTUnwrap(request.reviewID)
        XCTAssertTrue(request.requester == claimant && request.name == name)
        XCTAssertTrue(claimed.friendInvites?[reviewID]?.label == label)
        XCTAssertEqual(claimed.contacts[claimant.id]?.canSend, false)

        // Keep a different link open so both invalid requests go through the inbox scan.
        let revoked = try await source.issueLink(now: now)
        let cancelled = try await forwarded.previewLink(revoked, now: now)
        let invites = try await drew.state().friendInvites
        let revokeID = try XCTUnwrap(invites?.values.first { $0.challengeDigest == cancelled.challengeDigest }?.id)
        try await source.cancelLink(id: revokeID, now: now)
        let spareURL = try await source.issueLink(now: now)
        let spare = try await forwarded.previewLink(spareURL, now: now)
        let copy = try await forwarded.previewLink(url, now: now)
        try await bob.pairing.request(copy, name: secondName)
        try await bob.pairing.request(cancelled, name: secondName)
        let rejected = Array(try await bob.state().friendOutbox.keys)
        XCTAssertEqual(rejected.count, 2)
        try await bob.sync()
        evidence += try await inspect(endpoint, packets: rejected, marks: [away: 4])
        try await drew.sync()
        let reviewed = try await drew.state()
        XCTAssertEqual(reviewed.pendingFriendRequests?.count, 1)
        XCTAssertEqual(reviewed.pendingFriendRequests?[request.id]?.reviewID, reviewID)
        XCTAssertTrue(reviewed.pendingFriendRequests?[request.id]?.requester == claimant)
        XCTAssertNil(reviewed.friendInvites?[revokeID])
        XCTAssertTrue(reviewed.hasOpenFriendInvite(now: now))
        XCTAssertFalse(reviewed.canMessage(other.id, in: .direct(other.id)))

        try await drew.pairing.decide(reviewID, approve: true)
        let approving = try await drew.state()
        let acceptance = try XCTUnwrap(approving.friendOutbox.values.first)
        XCTAssertTrue(approving.contacts[claimant.id]?.canSend == true && approving.awaitsFriendConfirmation(claimant.id))
        // Nobody has to wait for the other phone. This goes out right behind the approval.
        let early = "Early text \(UUID())"
        let firstText = try await drew.exchange.sendText(early, to: claimant.id, expectedPolicy: .initial)
        try await drew.sync()
        evidence += try await inspect(endpoint, packets: rejected + [acceptance.deliveryID, firstText], marks: [away: 4])
        try await casey.sync()
        let welcomed = try await casey.state()
        XCTAssertTrue(welcomed.history.values.contains { $0.peer == issuer.id && $0.content == .text(early) })
        XCTAssertTrue(welcomed.name(of: issuer.id) == issuerName && claimed.name(of: claimant.id) == nil)
        // Sync uploads the automatic confirmation before returning.
        let client = drew.pairing.relay.authenticated(try approving.enrolled())
        let list = try await client.post(.list, Empty(), as: Listing.self)
        let ack = try XCTUnwrap(list.entries.first { $0.sender == claimant.id })
        XCTAssertFalse(ack.hasAttachment)
        evidence += try await inspect(endpoint, packets: rejected + [ack.deliveryID], marks: [away: 4, issuer.id: 1])
        try await drew.sync()
        try await bob.sync()
        let loser = try await bob.state()
        XCTAssertFalse(loser.canMessage(issuer.id, in: .direct(issuer.id)))
        for (from, to, peer, author) in [(drew, casey, claimant.id, issuer.id), (casey, drew, issuer.id, claimant.id)] {
            let state = try await from.state()
            let friend = try XCTUnwrap(state.contacts[peer])
            XCTAssertTrue(friend.connectedByLink && friend.canSend)
            XCTAssertFalse(friend.comparedLocally)
            let body = "Link text \(UUID())"
            let text = try await from.exchange.sendText(body, to: peer, expectedPolicy: .initial)
            try await from.sync()
            // Casey's phone has already told Drew's that the first text arrived.
            evidence += try await inspect(endpoint, packets: rejected + [text],
                                          marks: peer == claimant.id ? [away: 4] : [away: 4, peer: 1])
            try await to.sync()
            let received = try await to.state()
            XCTAssertTrue(received.history.values.contains {
                $0.peer == author && $0.content == .text(body) && $0.isUnread
            })
            sensitive.append(Data(body.utf8))
        }
        evidence += try await inspect(endpoint, packets: rejected, marks: [away: 4, claimant.id: 1])
        try await checkLinkVideo(endpoint, casey: casey, drew: drew, bob: bob, rejected: rejected, away: away)
        sensitive += [link.challenge, cancelled.challenge, spare.challenge, Data(name.utf8),
                      Data(secondName.utf8), Data(label.utf8), Data(issuerName.utf8), Data(early.utf8)]
        for shared in [url, revoked, spareURL] {
            sensitive.append(Data(try XCTUnwrap(shared.fragment).utf8))
        }
    }

    /// Two people who know each other only from a group become friends there. Nobody compares anything.
    private func checkGroupOffer(_ fixture: Fixture) async throws {
        let endpoint = fixture.endpoint
        let alice = try Client(aliceNamespace, endpoint), bob = try Client(bobNamespace, endpoint)
        let casey = try Client(caseyNamespace, endpoint)
        let b = try await bob.state().enrolled().card.id, c = try await casey.state().enrolled().card.id
        let creatorName = "Alice \(UUID())", title = "Second group \(UUID())"
        try await alice.pairing.setUsername(creatorName)
        let id = try await alice.groups.create(title: title, peers: [b, c])
        for phone in [alice, bob, casey, bob, casey] { try await phone.sync() }
        let before = try await bob.state(), other = try await casey.state()
        XCTAssertTrue((try? before.audience(for: id)) != nil && (try? other.audience(for: id)) != nil)
        XCTAssertFalse(before.compared(with: c) || before.canMessage(c, in: .direct(c)))
        let named = try await casey.state().username?.name, asking = try await bob.state().username?.name
        XCTAssertTrue(named != nil && before.name(of: c) == named)
        XCTAssertTrue(asking != nil && other.name(of: b) == asking)

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await bob.vault.transaction { try $0.offerFriendship(to: c, in: id, now: now) }
        try await bob.sync()
        evidence.append(try await snapshot(endpoint))
        try await casey.sync()
        let asked = try await casey.state()
        let request = try XCTUnwrap(asked.pendingFriendRequests?.values.first { $0.group == id })
        XCTAssertTrue(request.requester.id == b && request.name == asking)
        try await casey.pairing.decide(try XCTUnwrap(request.reviewID), approve: true)
        let body = "From the group \(UUID())"
        _ = try await casey.exchange.sendText(body, to: b, expectedPolicy: .initial)
        try await casey.sync()
        evidence.append(try await snapshot(endpoint))
        for phone in [bob, casey] { try await phone.sync() }
        let friends = try await bob.state(), back = try await casey.state()
        XCTAssertTrue(friends.history.values.contains { $0.conversation == .direct(c) && $0.content == .text(body) })
        XCTAssertTrue(friends.contacts[c]?.canSend == true && back.contacts[b]?.canSend == true)
        XCTAssertFalse(back.awaitsFriendConfirmation(b) || friends.compared(with: c) || back.compared(with: b))
        evidence.append(try await snapshot(endpoint))
        for text in [creatorName, title, body] { hide(text) }
    }

    /// Everything that the relay holds now, for the scan at the end.
    private func snapshot(_ endpoint: URL) async throws -> Data {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return try await session.data(from: endpoint.appending(path: "inspection")).0
    }

    private func checkLinkVideo(_ endpoint: URL, casey: Client, drew: Client, bob: Client,
                                rejected: [UUID], away: UUID) async throws {
        let sender = try await casey.state()
        let author = try sender.enrolled().card.id
        let recipient = try await drew.state().enrolled()
        let peer = recipient.card.id
        let connection = try XCTUnwrap(sender.contacts[peer])
        XCTAssertTrue(connection.connectedByLink && !connection.comparedLocally)
        XCTAssertFalse(sender.awaitsFriendConfirmation(peer))
        let (clip, metadata, marker) = try await video(casey.vault.videoFiles)
        let message = try await casey.exchange.sendVideo(clip, draft: metadata, to: .direct(peer),
                                                         playback: .once, retention: .replay,
                                                         expectedPolicy: nil, audience: nil)
        for _ in clip.manifest.parts { try await casey.sync() }
        let uploading = try await casey.state()
        let send = try XCTUnwrap(uploading.videoOutbox[clip.assetID])
        XCTAssertEqual(send.messageID, message)
        XCTAssertNil(send.batch)
        XCTAssertEqual(send.copies.map(\.peer.id), [peer])
        let delivery = try XCTUnwrap(send.copies.first?.deliveryID)
        try await casey.sync()
        let sent = try await casey.state()
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)
        XCTAssertTrue(sent.videoOutbox.isEmpty)
        let list = try await drew.pairing.relay.authenticated(recipient).post(.list, Empty(), as: Listing.self)
        XCTAssertTrue(list.entries.contains { $0.sender == author && $0.deliveryID == delivery && $0.hasAttachment })
        evidence += try await inspect(endpoint, packets: rejected, recipients: [peer], video: send, parts: clip.manifest.parts,
                                      marks: [away: 4])
        try await bob.expectVideoDenied(delivery)
        for _ in clip.manifest.parts { try await drew.sync() }
        try await drew.expectVideoDenied(delivery)
        evidence += try await inspect(endpoint, packets: rejected, video: send, marks: [away: 4, author: 1])

        let received = try await drew.state()
        let friend = try XCTUnwrap(received.contacts[author])
        XCTAssertTrue(friend.connectedByLink && !friend.comparedLocally)
        let id = try XCTUnwrap(received.videos.first { $0.value.deliveryID == delivery }?.key)
        let video = try XCTUnwrap(received.video(for: id, in: .direct(author), now: Date()))
        XCTAssertTrue(video.messageID == message && video.manifest == clip.manifest && video.key == clip.key)
        XCTAssertTrue(video.retention == .replay && video.playback == .once && video.hasAudio)
        let local = SealedVideo(manifest: video.manifest, key: video.key, assetID: id)
        let end = Int64(try video.manifest.validate())
        let tail = try VideoParts.read((end - Int64(marker.count))..<end, from: local, in: drew.vault.videoFiles.committed)
        XCTAssertTrue(tail == marker)

        let thread = try await drew.vault.inspect { state, vault in
            VerifiedThread(for: .direct(author), state: state, vault: vault)
        }
        let viewer = Viewer(vault: drew.vault)
        defer { viewer.setActive(false) }
        viewer.update(thread, deadline: nil)
        try await viewer.openVideo(id, now: Date())
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        XCTAssertNotNil(player.layer.player?.currentItem)
        viewer.dismiss()
        try viewer.replayVideo(id)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replayVideo(id))
        let spent = try await drew.state()
        XCTAssertTrue(spent.videos[id] == nil && spent.videoAssets[id] == nil)
    }

    private func checkDirectRoundTrip(_ fixture: Fixture) async throws {
        let endpoint = fixture.endpoint
        let expectedSize = CGSize(width: 64, height: 48)
        let first = try photo(.red, size: expectedSize)
        let reply = try photo(.blue, size: CGSize(width: 32, height: 40))
        let testText = "Mirage offline test \(UUID().uuidString)"
        let a: Card, b: Card, delivery: UUID
        do {
            let alice = try Client(aliceNamespace, endpoint)
            do {
                let bob = try Client(bobNamespace, endpoint)
                a = try await alice.pairing.enroll()
                b = try await bob.pairing.enroll()
                try await alice.verify(bob)
                try await alice.sync()
                try await bob.sync()
                try await alice.sync()
            }
            // Bob has no running client while Alice uploads.
            delivery = try await alice.exchange.send(first, to: b.id, seconds: 10, retention: .replay)
            let text = try await alice.exchange.sendText(testText, to: b.id, expectedPolicy: .initial)
            let timer = try await alice.exchange.setDuration(.thirtyDays, for: b.id)
            try await alice.sync()
            evidence += try await inspect(endpoint, packets: [text, timer], photos: [delivery: first])
        }

        let sender: Account, receiver: Account, single: UUID, remote: UUID
        do {
            let restartedAlice = try Client(aliceNamespace, endpoint)
            let restartedBob = try Client(bobNamespace, endpoint)
            sender = try await restartedAlice.vault.transaction { try $0.enrolled() }
            receiver = try await restartedBob.vault.transaction { try $0.enrolled() }
            XCTAssertTrue(sender.card == a && receiver.card == b && sender.credential != receiver.credential)
            try await restartedBob.sync()
            single = try await restartedBob.onlyPhoto()
            let viewer = Viewer(vault: restartedBob.vault)
            let image = try await viewer.open(single, now: Date())
            let firstRenderSize = CGSize(width: image.width, height: image.height)
            XCTAssertEqual(firstRenderSize, expectedSize)
            let downloaded = try await restartedBob.state()
            XCTAssertNil(downloaded.pendingOpens?[single])
            let token = try XCTUnwrap(downloaded.history[single]?.openToken)
            sensitive += [Data(token.uuidString.utf8), Data(token.relayID.utf8), Data("mirage-snap-open-v1".utf8)]
            viewer.didDisplay()
            try await restartedBob.vault.waitForOpenReceipt(single)
            let displayed = try await restartedBob.state()
            let receipt = try XCTUnwrap(displayed.pendingOpens?[single]?.deliveryID)
            viewer.dismiss()
            try await restartedBob.sync()
            evidence += try await inspect(endpoint, packets: [receipt], marks: [a.id: 1])
            try await restartedAlice.sync()
            let acknowledged = try await restartedAlice.state()
            let sent = try XCTUnwrap(acknowledged.history.values.first { $0.outgoing && $0.temporaryExpiry != nil })
            XCTAssertEqual(sent.openedBy, [b.id])
            let unread = try XCTUnwrap(acknowledged.history.values.first { $0.content == .text(testText) })
            XCTAssertTrue(unread.stage == .delivered && unread.receivers.map(\.id) == [b.id])
            do {
                _ = try await restartedBob.pairing.relay.authenticated(receiver).post(
                    .fetch, ["deliveryID": delivery.uuidString.lowercased()], as: Empty.self)
                XCTFail("Relay served a delivery after durable receipt")
            } catch Relay.Failure.status(let statusCode) {
                XCTAssertEqual(statusCode, 404)
            }

            let policy = ChatPolicy(duration: .thirtyDays, revision: 1, author: a.id)
            let saved = try await restartedBob.exchange.send(reply, to: a.id, seconds: nil, retention: .saved,
                                                             expectedPolicy: policy)
            try await restartedBob.sync()
            evidence += try await inspect(endpoint, photos: [saved: reply])
            try await restartedAlice.sync()
            let local = try await restartedBob.onlyPhoto()
            remote = try await restartedAlice.onlyPhoto()
            let replyDuration = try await restartedAlice.vault.inspect { state, _ in
                state.history[remote]?.policy?.duration
            }
            XCTAssertEqual(replyDuration, .thirtyDays)
            _ = try await viewer.open(local, now: Date())
            try await viewer.deleteSaved(local)
            viewer.setActive(false)
            let recipient = Viewer(vault: restartedAlice.vault)
            _ = try await recipient.open(remote, now: Date())
            recipient.setActive(false)
        }

        let afterDeletion = try Client(bobNamespace, endpoint)
        let (remaining, history, remoteDuration) = try await afterDeletion.vault.inspect { state, _ in
            (state.inbox.count, state.history.values.filter { $0.peer == a.id }, state.policy(for: a.id).duration)
        }
        XCTAssertEqual(remaining, 0)
        let restartedBodies = history.compactMap { item -> String? in
            guard case .text(let body) = item.content else { return nil }
            XCTAssertTrue(item.isUnread)
            XCTAssertNil(item.deadline)
            XCTAssertEqual(item.policy?.duration, .oneDay)
            return body
        }
        XCTAssertTrue(restartedBodies == [testText])
        XCTAssertEqual(history.filter { $0.content == .setting }.count, 1)
        XCTAssertEqual(remoteDuration.rawValue, 2_592_000)
        do {
            _ = try await Viewer(vault: afterDeletion.vault).open(single, now: Date())
            XCTFail("Reopened a spent photo")
        } catch Viewer.Failure.unavailable {}
        let reopened = try await Viewer(vault: Vault(namespace: aliceNamespace)).open(remote, now: Date())
        XCTAssertEqual(CGSize(width: reopened.width, height: reopened.height), CGSize(width: 32, height: 40))
        evidence += try await inspect(endpoint, marks: [b.id: 1])
        sensitive += [Data(testText.utf8), sender.credential, receiver.credential]
        photos += [first, reply]
    }

    private func checkGroupRoundTrip(_ fixture: Fixture) async throws {
        let endpoint = fixture.endpoint
        let title = "Mirage group \(UUID())"
        let groupTitleBytes = Data(title.utf8)
        let body = "Offline text \(UUID())", reply = "Group reply \(UUID())", fresh = "New roster \(UUID())"
        let size = CGSize(width: 47, height: 51)
        let shared = try photo(.purple, size: size), stale = try photo(.orange, size: size)
        let casey = try Client(caseyNamespace, endpoint), drew = try Client(drewNamespace, endpoint)
        let caseyID = try await casey.pairing.enroll().id
        let drewID = try await drew.pairing.enroll().id
        let creator: UUID, sender: UUID, id: UUID
        do {
            let alice = try Client(aliceNamespace, endpoint)
            creator = try await alice.state().enrolled().card.id
            sender = try await Client(bobNamespace, endpoint).state().enrolled().card.id
            for peer in [casey, drew] {
                try await alice.verify(peer)
                try await alice.sync()
                try await peer.sync()
                try await alice.sync()
                sensitive.append(try await peer.state().enrolled().credential)
            }
            id = try await alice.groups.create(title: title, peers: [sender, caseyID])
        }

        // No creator client runs while the other members set the timer, exchange messages and consume
        // the first recipient's replay. They have never compared anything.
        let policy = ChatPolicy(duration: .oneHour, revision: 1, author: sender)
        let text: UUID, replay: UUID, staleMessage: UUID
        do {
            let bob = try Client(bobNamespace, endpoint)
            try await bob.sync()
            try await casey.sync()
            let verified = try await bob.state()
            XCTAssertFalse(verified.compared(with: caseyID))
            XCTAssertEqual(verified.groups[id]?.pendingConfirmations.isEmpty, true)
            let bobFriends = Inbox(verified).friends.map(\.id)
            XCTAssertFalse(bobFriends.contains(caseyID))
            XCTAssertTrue(verified.canMessage(caseyID, in: .group(id)))
            XCTAssertFalse(verified.canMessage(caseyID, in: .direct(caseyID)))
            do {
                _ = try await bob.exchange.sendText(body, to: caseyID, expectedPolicy: .initial)
                XCTFail("A shared group granted DM access")
            } catch Pairing.Failure.notReady {}
            let initial = try verified.audience(for: id)
            XCTAssertEqual(initial.policy, .initial)
            let timer = try await bob.exchange.sendGroup(.timer(.oneHour), expected: initial)
            try await bob.sync()
            let roster = try await bob.state().audience(for: id)
            XCTAssertEqual(roster.policy, policy)
            text = try await bob.exchange.sendGroup(.text(body), expected: roster)
            replay = try await bob.exchange.sendGroup(.photo(shared, seconds: 10, retention: .replay), expected: roster)
            try await bob.sync()
            evidence += try await inspect(endpoint, packets: [text], photos: [replay: shared],
                                          group: id, recipients: [creator, caseyID], timer: timer)
            try await casey.sync()
            let received = try await casey.state()
            XCTAssertTrue(received.groups[id]?.title == title)
            XCTAssertEqual(try received.audience(for: id).policy, policy)
            XCTAssertFalse(received.canMessage(sender, in: .direct(sender)))
            try await checkViews(casey, in: id, text: text, body: body, policy: policy, replay: replay, size: size)
            _ = try await casey.exchange.sendGroup(.text(reply), expected: roster)
            try await casey.sync()
            try await bob.sync()
            let before = try await bob.state()
            XCTAssertTrue(before.history.values.contains { $0.peer == id && $0.author == caseyID && $0.content == .text(reply) })
            XCTAssertEqual(before.policy(for: creator).duration, .thirtyDays)
            for message in [text, replay] {
                let read = try await bob.item(message)
                XCTAssertTrue(read.stage == .read && read.readers.map(\.id) == [caseyID])
            }

            // Queue locally and stop Bob before any upload.
            staleMessage = try await bob.exchange.sendGroup(.photo(stale, seconds: 10, retention: .replay), expected: roster)
            let queued = try await bob.state()
            XCTAssertNotNil(queued.groupOutbox[staleMessage])
        }

        let beforeRemoval = try await casey.state().history.values.compactMap { $0.group?.messageID }
        let alice = try Client(aliceNamespace, endpoint)
        try await alice.sync()
        // Everyone may know who opened a snap, but only its author who read a text.
        let opened = try await alice.item(replay), unread = try await alice.item(text)
        XCTAssertTrue(opened.readers.map(\.id) == [caseyID] && unread.readers.isEmpty)
        let receipt = try await checkViews(alice, in: id, text: text, body: body, policy: policy, replay: replay, size: size)
        let current = try await alice.state().audience(for: id)
        XCTAssertEqual(current.policy, policy)
        try await alice.groups.remove(caseyID, from: current)
        let reduced = try await alice.state().roster(for: id)
        try await alice.groups.replace(reduced, peers: [sender, drewID])

        var bob = try Client(bobNamespace, endpoint)
        try await bob.sync()
        let stopped = try await bob.state()
        let failed = try XCTUnwrap(stopped.history.values.first { $0.group?.messageID == staleMessage })
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.progress?.requiresReview, true)
        XCTAssertNil(stopped.groupOutbox[staleMessage])
        XCTAssertFalse(stopped.attachmentIDs.contains(failed.id))
        XCTAssertEqual(Set(try stopped.audience(for: id).members.map(\.id)), [creator, sender, drewID])
        // Bob and Alice each told Casey that the reply arrived, before the removal.
        evidence += try await inspect(endpoint, marks: [caseyID: 2])

        try await drew.sync()
        let joined = try await drew.state()
        XCTAssertEqual(try joined.roster(for: id).policy, policy)
        XCTAssertTrue(joined.history.isEmpty && joined.inbox.isEmpty)
        // These two do compare. Builds before 10 wait for this confirmation.
        try await bob.verify(drew, in: id)
        let compared = try await bob.state()
        let proof = try XCTUnwrap(compared.groups[id]?.pendingConfirmations.first?.confirmation)
        try await bob.sync()
        evidence += try await inspect(endpoint, packets: [proof.messageID], group: id, recipients: [drewID],
                                      verificationPeer: drewID, marks: [caseyID: 2])
        for phone in [drew, bob] { try await phone.sync() }
        let revised = try await bob.state().audience(for: id)
        XCTAssertEqual(Set(revised.members.map(\.id)), [creator, sender, drewID])
        let freshMessage = try await bob.exchange.sendGroup(.text(fresh), expected: revised)
        try await bob.sync()
        evidence += try await inspect(endpoint, packets: [freshMessage], group: id, recipients: [creator, drewID],
                                      marks: [caseyID: 2])
        for phone in [alice, drew, casey] { try await phone.sync() }
        let archived = try await casey.state()
        XCTAssertEqual(archived.groups[id]?.active, false)
        let caseyNewMessageIDs = Set(archived.history.values.compactMap { $0.group?.messageID }).subtracting(beforeRemoval)
        XCTAssertTrue(caseyNewMessageIDs.isEmpty)
        let newMember = try await Client(drewNamespace, endpoint).state()
        let drewReceivedIDs = newMember.history.values.compactMap { $0.group?.messageID }
        XCTAssertEqual(drewReceivedIDs, [freshMessage])
        XCTAssertTrue(newMember.inbox.isEmpty)
        let owner = try await alice.state()
        for state in [newMember, owner] {
            XCTAssertTrue(state.history.values.contains {
                $0.group?.messageID == freshMessage && $0.author == sender && $0.content == .text(fresh) && $0.policy == policy
            })
        }
        try await exerciseVideoExchange(endpoint, bob: &bob, alice: alice, drew: drew, casey: casey, roster: revised,
                                        receipt: receipt)

        try await checkGroupReaction(endpoint, to: freshMessage, by: drew, others: [alice, bob], excluding: casey)

        // After Drew leaves, ordinary group content also has a single recipient.
        try await drew.groups.leave(id, expected: revised)
        try await bob.sync()
        let pair = try await bob.state().audience(for: id)
        XCTAssertEqual(Set(pair.members.map(\.id)), [creator, sender])
        let last = "After departure \(UUID())"
        let lastMessage = try await bob.exchange.sendGroup(.text(last), expected: pair)
        try await bob.sync()
        evidence += try await inspect(endpoint, packets: [lastMessage], group: id, recipients: [creator], members: 2)
        try await alice.sync()
        let received = try await alice.state()
        XCTAssertTrue(received.history.values.contains {
            $0.group?.messageID == lastMessage && $0.content == .text(last) && $0.policy == policy
        })
        evidence += try await inspect(endpoint, marks: [sender: 1])
        XCTAssertTrue(evidence.allSatisfy { $0.range(of: groupTitleBytes) == nil })
        sensitive += [groupTitleBytes, Data(body.utf8), Data(reply.utf8), Data(fresh.utf8), Data(last.utf8)]
        photos += [shared, stale]
    }

    /// Each other member gets their own encrypted copy, and someone who was removed gets nothing.
    private func checkGroupReaction(_ endpoint: URL, to message: UUID, by reactor: Client, others: [Client],
                                    excluding former: Client) async throws {
        let person = try await reactor.state().enrolled().card.id
        let deliveries = try await reactor.react(groupEmoji, to: message)
        XCTAssertEqual(deliveries.count, others.count)
        try await reactor.sync()
        evidence += try await inspect(endpoint, packets: deliveries)
        try await former.sync()
        evidence += try await inspect(endpoint, packets: deliveries)
        for phone in others {
            try await phone.sync()
            let item = try await phone.item(message)
            XCTAssertTrue(item.reaction(of: person) == groupEmoji)
        }
        evidence += try await inspect(endpoint)
        let sent = try await reactor.state(), excluded = try await former.state()
        XCTAssertEqual(sent.pendingEvents?.isEmpty, true)
        XCTAssertFalse(excluded.history.values.contains(where: \.hasReactions))
    }

    /// Two friends who already know that both have Build 7.
    private func checkSavedMedia(_ fixture: Fixture) async throws {
        let endpoint = fixture.endpoint
        let alice = try Client(aliceNamespace, endpoint), bob = try Client(bobNamespace, endpoint)
        let a = try await alice.state().enrolled().card.id, b = try await bob.state().enrolled().card.id
        for (phone, peer) in [(alice, b), (bob, a)] {
            let state = try await phone.state()
            XCTAssertEqual(state.build7Peers?.contains(peer), true)
        }
        let timer = try await alice.exchange.setDuration(.oneHour, for: b)
        try await alice.sync()
        // Bob still has to hear that the last group text arrived.
        evidence += try await inspect(endpoint, packets: [timer], marks: [b: 1])
        try await bob.sync()
        let policy = try await bob.state().policy(for: a)
        XCTAssertEqual(policy.duration, .oneHour)

        let photo = try await libraryPhoto(in: alice.vault)
        let message = try await alice.exchange.send(photo, to: b, seconds: nil, retention: .saved, expectedPolicy: policy)
        try await alice.sync()
        evidence += try await inspect(endpoint, photos: [message: photo])
        try await bob.sync()
        let received = try await bob.item(message)
        let viewer = Viewer(vault: bob.vault)
        let image = try await viewer.open(received.id, now: Date())
        XCTAssertEqual(CGSize(width: image.width, height: image.height), CGSize(width: 200, height: 300))
        viewer.setActive(false)

        try await checkReaction(endpoint, to: message, by: bob, seenBy: alice)
        try await checkSaveNotice(endpoint, of: message, by: bob, author: alice)
        try await checkLongVideo(endpoint, from: alice, to: bob, policy: policy)
        evidence += try await inspect(endpoint, marks: [a: 1])
        try await checkStory(endpoint)
        // Nothing of the story waits for anyone, and the syncs took the last receipt along.
        evidence += try await inspect(endpoint)
        photos.append(photo)

        // As the extension takes one on a push: the picture comes apart from its packet, and Alice hears of it at once.
        let last = try self.photo(.green, size: CGSize(width: 40, height: 30))
        let pushed = try await alice.exchange.send(last, to: b, seconds: nil, retention: .replay, expectedPolicy: policy)
        try await alice.sync()
        evidence += try await inspect(endpoint, photos: [pushed: last])
        let taken = try await bob.exchange.receiveOnPush(now: Date(), deadline: .now + .seconds(15)) { false }
        XCTAssertEqual(taken, Exchange.Taken(stored: 1, left: 0))
        evidence += try await inspect(endpoint, marks: [a: 1])
        try await alice.sync()
        let told = try await alice.item(pushed)
        XCTAssertEqual(told.stage, .delivered)
        photos.append(last)
    }

    /// A HEIC as a camera stores it: on its side, with a place, a time and the camera's name.
    private func libraryPhoto(in vault: Vault) async throws -> SealedPhoto {
        let camera = "Camera \(UUID())", taken = "2026:01:02 03:04:05"
        let size = CGSize(width: 300, height: 200), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image {
            UIColor.green.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        }
        let original = URL.temporaryDirectory.appending(path: UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: original) }
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(original as CFURL, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(image.cgImage), [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: camera],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let details = [camera, taken].map { Data($0.utf8) }
        let bytes = try Data(contentsOf: original)
        XCTAssertTrue(details.allSatisfy { bytes.range(of: $0) != nil })
        let picked = try LibraryFile(copying: original, to: vault.videoFiles.scratch)
        let photo = try await LibraryImporter().photo(from: picked).0
        let sent = try AES.GCM.open(AES.GCM.SealedBox(combined: photo.ciphertext), using: SymmetricKey(data: photo.key))
        XCTAssertTrue(details.allSatisfy { sent.range(of: $0) == nil })
        sensitive += details
        return photo
    }

    private func checkReaction(_ endpoint: URL, to message: UUID, by reactor: Client, seenBy author: Client) async throws {
        let person = try await reactor.state().enrolled().card.id
        let a = try await author.state().enrolled().card.id
        for choice in [directEmoji, nil] {
            let deliveries = try await reactor.react(choice, to: message)
            XCTAssertEqual(deliveries.count, 1)
            try await reactor.sync()
            // The first time, the author hasn't heard that the item arrived. A reaction gets no mark.
            evidence += try await inspect(endpoint, packets: deliveries, marks: choice == nil ? [:] : [a: 1])
            try await author.sync()
            evidence += try await inspect(endpoint)
            let item = try await author.item(message)
            XCTAssertTrue(item.reaction(of: person) == choice)
            // Nil could also mean that nothing arrived.
            XCTAssertEqual(item.reactions?[person]?.revision, choice == nil ? 2 : 1)
        }
    }

    /// The sender's own copy runs out before the other person saves theirs.
    private func checkSaveNotice(_ endpoint: URL, of message: UUID, by saver: Client, author: Client) async throws {
        let a = try await author.state().enrolled().card.id, b = try await saver.state().enrolled().card.id
        let own = try await author.item(message), copy = try await saver.item(message)
        let viewer = Viewer(vault: author.vault, wall: { Date() + 3601 }, monotonic: { .now })
        try await viewer.sweep()
        viewer.setActive(false)
        let before = try await author.state()
        XCTAssertTrue(before.history[own.id] == nil && !before.attachmentIDs.contains(own.id))
        XCTAssertFalse(before.inbox.contains { $0.snap.messageID == message })

        // Nothing leaves this phone before Photos has the picture.
        func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
        let started = now()
        let prepared = try await saver.vault.transaction { try $0.prepareSaveNotice(for: copy.id, now: started) }
        let notice = try XCTUnwrap(prepared), key = SaveNotice.key(notice)
        try await saver.sync()
        evidence += try await inspect(endpoint)
        let finished = now()
        try await saver.vault.transaction { $0.finishSave(notice, succeeded: true, now: finished) }
        try await saver.sync()
        let waiting = try await saver.state()
        let sent = try XCTUnwrap(waiting.pendingEvents?[key])
        XCTAssertEqual(sent.delivered, true)
        evidence += try await inspect(endpoint, packets: [sent.deliveryID])

        try await author.sync()
        let told = try await author.state()
        let rows = told.history.values.filter(\.isNotice).filter { $0.content != .setting }
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.content == .savedNotice(.photo) && row.conversation == .direct(b) && row.author == b)
        XCTAssertTrue(row.isUnread)
        XCTAssertNil(told.history[own.id])

        // The answer ends the saver's daily reminders.
        let account = try waiting.enrolled()
        let list = try await saver.pairing.relay.authenticated(account).post(.list, Empty(), as: Listing.self)
        XCTAssertEqual(list.entries.count, 1)
        let answer = try XCTUnwrap(list.entries.first)
        XCTAssertTrue(answer.sender == a && !answer.hasAttachment)
        evidence += try await inspect(endpoint, packets: [answer.deliveryID])
        try await saver.sync()
        let done = try await saver.state()
        XCTAssertTrue(done.pendingEvents?[key] == nil && done.history[copy.id]?.saveNotice == notice)
        evidence += try await inspect(endpoint)
        sensitive += [notice.uuidString, notice.relayID].map { Data($0.utf8) }
    }

    /// More parts than Build 6 accepts, sent while the two friends keep talking. A packet sealed before the
    /// upload couldn't be opened after this many replies.
    private func checkLongVideo(_ endpoint: URL, from sender: Client, to recipient: Client, policy: ChatPolicy) async throws {
        let a = try await sender.state().enrolled().card.id, b = try await recipient.state().enrolled().card.id
        let text = "Caption 🌘 \(UUID())"
        hide(text)
        let caption = try XCTUnwrap(SnapCaption(text: text, y: 0.7))
        let drawing = try XCTUnwrap(SnapDrawing([.init(color: [255, 59, 48], width: 0.01, points: (0..<900).map {
            CGPoint(x: Double($0 % 97) / 200, y: $0.isMultiple(of: 2) ? 0.1 : 0.9)
        })]))
        let (clip, metadata, marker) = try await video(sender.vault.videoFiles, quality: .hd30, parts: 65, caption: caption,
                                                       drawing: drawing)
        let parts = clip.manifest.parts
        _ = try await sender.exchange.sendVideo(clip, draft: metadata, to: .direct(b), playback: .loop, retention: .saved,
                                                expectedPolicy: policy, audience: nil)
        func queued() async throws -> VideoSend? { try await sender.state().videoOutbox[clip.assetID] }
        try await sender.sync()
        let started = try await queued()
        let send = try XCTUnwrap(started)
        XCTAssertEqual(send.lastPart, 0)
        XCTAssertTrue(send.batch == nil && send.copies.count == 1)
        let delivery = try XCTUnwrap(send.copies.first?.deliveryID)
        evidence += try await inspect(endpoint, reserved: send, parts: [parts[0]])
        for round in 1...8 {
            for (from, to, peer, author) in [(sender, recipient, b, a), (recipient, sender, a, b)] {
                let body = "Round \(round) \(UUID())"
                _ = try await from.exchange.sendText(body, to: peer, expectedPolicy: policy)
                try await from.sync()
                try await to.sync()
                let state = try await to.state()
                XCTAssertTrue(state.history.values.contains { $0.author == author && $0.content == .text(body) })
                sensitive.append(Data(body.utf8))
            }
        }
        while let current = try await queued(), let last = current.lastPart, last < parts.count - 1 {
            XCTAssertTrue(current.copies[0].packet == nil && !current.submitted, "Sealed before the upload finished")
            try await sender.sync()
            let next = try await queued()
            XCTAssertGreaterThan(try XCTUnwrap(next?.lastPart), last)
        }
        // The last round's text arrived at the sender.
        evidence += try await inspect(endpoint, reserved: send, parts: parts, marks: [b: 1])
        try await sender.sync()
        let sent = try await sender.state()
        XCTAssertTrue(sent.videoOutbox.isEmpty && sent.history[clip.assetID]?.status == .sent)
        evidence += try await inspect(endpoint, recipients: [b], video: send, parts: parts, marks: [b: 1])

        // As the app loads it, with as many parts in each sync as there is time for.
        let phone = try Client(bobNamespace, endpoint)
        let exchange = Exchange(vault: phone.vault, relay: phone.pairing.relay)
        var syncs = 1
        while try await exchange.sync(now: Date()) { syncs += 1 }
        XCTAssertLessThan(syncs, parts.count)
        try await phone.expectVideoDenied(delivery)
        evidence += try await inspect(endpoint, video: send, marks: [a: 1])
        let received = try await phone.state()
        let id = try XCTUnwrap(received.videos.first { $0.value.deliveryID == delivery }?.key)
        let copy = try XCTUnwrap(received.video(for: id, in: .direct(a), now: Date()))
        XCTAssertTrue(copy.manifest == clip.manifest && copy.key == clip.key && copy.caption == caption && copy.drawing == drawing)
        XCTAssertTrue(copy.quality == .hd30 && copy.width == 1920 && copy.height == 1080 && copy.hasAudio)
        let end = Int64(try copy.manifest.validate())
        let local = SealedVideo(manifest: copy.manifest, key: copy.key, assetID: id)
        let tail = try VideoParts.read((end - Int64(marker.count))..<end, from: local, in: phone.vault.videoFiles.committed)
        XCTAssertTrue(tail == marker)
        let thread = try await phone.vault.inspect { state, vault in
            VerifiedThread(for: .direct(a), state: state, vault: vault)
        }
        let viewer = Viewer(vault: phone.vault)
        defer { viewer.setActive(false) }
        viewer.update(thread, deadline: nil)
        try await viewer.openVideo(id, now: Date())
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        XCTAssertNotNil(player.layer.player?.currentItem)
    }

    /// Posted, watched, answered and taken back, with what the relay holds at each step.
    private func checkStory(_ endpoint: URL) async throws {
        let author = try Client(aliceNamespace, endpoint), friend = try Client(bobNamespace, endpoint)
        let a = try await author.state().enrolled().card.id, b = try await friend.state().enrolled().card.id
        // Each phone says that it knows stories, then hears it about the other.
        for phone in [author, friend, author] { try await phone.sync() }
        let known = try await author.state(), others = try XCTUnwrap(known.storyPeers).subtracting([b])
        XCTAssertEqual(known.storyPeers?.contains(b), true)
        // They are left out, so nothing may wait for them afterwards.
        XCTAssertFalse(others.isEmpty)
        try await author.vault.transaction { $0.storySettings.excluded = others }

        let picture = try photo(.systemTeal, size: CGSize(width: 900, height: 1600)), jpeg = try PhotoCodec.copy(picture)
        let preview = try PhotoCodec.preview(of: PhotoCodec.render(picture))
        let sealed = try VideoParts.seal(jpeg, in: author.vault.videoFiles.staging, id: UUID())
        let story = try await author.exchange.postStory(sealed, content: StoryContent(media: .photo, preview: preview))
        sensitive += [story.key, jpeg, preview] + [story.message.uuidString, story.message.relayID].map { Data($0.utf8) }
        for text in ["mirage-story-v1", "storyResponses", "storiesDeleted", "watchedAt", "hearted"] { hide(text) }
        for _ in 0..<3 { try await author.sync() }
        let sent = try await author.state()
        XCTAssertTrue(sent.videoOutbox.isEmpty)
        XCTAssertEqual(sent.story(story.reference)?.recipients, [b: .sent])
        evidence.append(try await snapshot(endpoint))

        for _ in 0..<2 { try await friend.sync() }
        let received = try await friend.state(), copy = try XCTUnwrap(received.story(story.reference))
        XCTAssertTrue(copy.author == a && copy.key == story.key && copy.content == story.content && copy.recipients == nil)
        XCTAssertFalse(received.history.values.contains { $0.reference == story.reference })
        XCTAssertTrue(received.videoInbox.isEmpty, "Photos load by themselves")
        let bytes = try VideoParts.read(copy.sealed, in: friend.vault.videoFiles.committed, limit: PhotoCodec.maximumJPEGBytes)
        XCTAssertEqual(bytes, jpeg)

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await friend.vault.transaction { state in
            state.noteStorySeen(story.reference, now: now)
            state.setStoryHeart(true, on: story.reference, now: now)
        }
        try await friend.sync()
        evidence.append(try await snapshot(endpoint))
        try await author.sync()
        let answered = try await author.state()
        let viewers = answered.viewers(of: try XCTUnwrap(answered.story(story.reference)))
        XCTAssertEqual(viewers.map(\.peer), [b])
        XCTAssertTrue(viewers.first?.hearted == true && viewers.first?.watched != nil)

        try await author.vault.transaction { $0.deleteStory(story.reference, now: now) }
        try await author.sync()
        evidence.append(try await snapshot(endpoint))
        try await friend.sync()
        let gone = try await friend.state()
        XCTAssertNil(gone.story(story.reference))
        XCTAssertNil(gone.videoAssets[copy.asset])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try friend.vault.videoFiles.committed.appending(path: copy.asset.uuidString).path))
    }

    // A legal MP4 free-space box takes a short, playable fixture across the
    // first part boundary without holding a movie-sized buffer in memory.
    private func video(_ files: VideoFiles, quality: VideoQuality = .hd60, parts: Int = 2,
                       caption: SnapCaption? = nil, drawing: SnapDrawing? = nil) async throws -> (SealedVideo, VideoMetadata, Data) {
        let draft = try await SyntheticScenario.movie(files, quality: quality, audio: true)
        let padding = UInt32((parts - 1) * VideoManifest.partSize)
        let marker = Data(UUID().uuidString.utf8)
        let header: Data
        do {
            let file = try FileHandle(forUpdating: draft.url)
            defer { try? file.close() }
            header = try XCTUnwrap(file.read(upToCount: 48))
            let end = try file.seekToEnd()
            try file.write(contentsOf: withUnsafeBytes(of: padding.bigEndian) { Data($0) } + Data("free".utf8))
            try file.seek(toOffset: end + UInt64(padding) - UInt64(marker.count))
            try file.write(contentsOf: marker)
        }
        let sealed = try files.sealRecording(file: draft.url, id: UUID())
        XCTAssertEqual(sealed.manifest.parts.count, parts)
        // The probe matches each stored binary to this ciphertext by size and digest.
        let privateBytes = [sealed.key, header, marker]
        for part in sealed.manifest.parts {
            let bytes = try VideoParts.ciphertext(part, assetID: sealed.assetID, in: files.staging)
            XCTAssertTrue(privateBytes.allSatisfy { bytes.range(of: $0) == nil })
        }
        sensitive += privateBytes
        let metadata = VideoMetadata(quality: draft.quality, durationMS: draft.durationMS, hasAudio: draft.hasAudio,
                                     caption: caption, drawing: drawing)
        return (sealed, metadata, marker)
    }

    private func exerciseVideoExchange(_ endpoint: URL, bob: inout Client, alice: Client, drew: Client,
                                       casey: Client, roster: GroupAudience, receipt: UUID) async throws {
        let first = try await alice.state().enrolled().card.id
        let later = try await drew.state().enrolled().card.id
        let author = try await bob.state().enrolled().card.id
        let (clip, metadata, _) = try await video(bob.vault.videoFiles)
        let parts = clip.manifest.parts
        let message = try await bob.exchange.sendVideo(clip, draft: metadata, to: .group(roster.id),
                                                        playback: .loop, retention: .saved,
                                                        expectedPolicy: roster.policy, audience: roster)
        // Alice and Drew each have Bob's text, and Alice opened his snap.
        evidence += try await inspect(endpoint, packets: [receipt], parts: [], marks: [author: 2])
        try await bob.sync()
        let interrupted = try await bob.state()
        let send = try XCTUnwrap(interrupted.videoOutbox[clip.assetID])
        XCTAssertEqual(send.lastPart, 0)
        XCTAssertNotNil(send.uploadID)
        XCTAssertEqual(send.messageID, message)
        XCTAssertEqual(send.copies.count, 2)
        let a = try XCTUnwrap(send.copies.first { $0.peer.id == first }?.deliveryID)
        let d = try XCTUnwrap(send.copies.first { $0.peer.id == later }?.deliveryID)
        XCTAssertNotEqual(a, d)
        XCTAssertTrue(send.copies.allSatisfy { $0.packet == nil && $0.descriptor != nil })
        evidence += try await inspect(endpoint, reserved: send, parts: [try XCTUnwrap(parts.first)])

        // Relaunch with only the first part in R2. Resume the same reservation,
        // then publish a separate Signal packet to each current member.
        bob = try Client(bobNamespace, endpoint)
        try await bob.sync()
        let resumed = try await bob.state().videoOutbox[clip.assetID]
        XCTAssertTrue(resumed?.uploadID == send.uploadID && resumed?.lastPart == 1)
        XCTAssertEqual(resumed?.isSealed, false)
        evidence += try await inspect(endpoint, reserved: send, parts: parts)
        // The relay takes the commit with its new digests, but the answer is lost. After another
        // relaunch the same packets and digests go again, and the relay must recognize them.
        bob = try Client(bobNamespace, endpoint, losing: .videoCommit)
        do {
            try await bob.sync()
            XCTFail("Expected to lose the answer")
        } catch URLError.timedOut {}
        let waiting = try await bob.state()
        let unanswered = try XCTUnwrap(waiting.videoOutbox[clip.assetID])
        XCTAssertTrue(unanswered.submitted && unanswered.isSealed && unanswered.admitted != true)
        XCTAssertTrue(unanswered.copies.allSatisfy { $0.descriptor == nil }, "The key outlived its use")
        evidence += try await inspect(endpoint, group: roster.id, recipients: [first, later], video: unanswered, parts: parts)
        bob = try Client(bobNamespace, endpoint)
        try await bob.exchange.sync(now: Date() + 3) // Past the wait after a failed try.
        let sent = try await bob.state()
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)
        XCTAssertTrue(sent.videoOutbox.isEmpty)
        evidence += try await inspect(endpoint, group: roster.id, recipients: [first, later], video: send, parts: parts)
        try await casey.sync()
        let excluded = try await casey.state()
        XCTAssertTrue(excluded.videos.isEmpty && excluded.videoInbox.isEmpty)
        for delivery in [a, d] { try await casey.expectVideoDenied(delivery) }

        try await alice.sync()
        let partial = try await alice.state()
        XCTAssertTrue(partial.videos.isEmpty && partial.videoDownloads.values.first == clip.manifest)
        evidence += try await inspect(endpoint, group: roster.id, recipients: [first, later], video: send, parts: parts)
        try await alice.sync()
        try await alice.expectVideoDenied(a)
        try await alice.expectVideoDenied(d)
        evidence += try await inspect(endpoint, group: roster.id, recipients: [later], video: send, parts: parts,
                                      marks: [author: 1])
        try await checkSavedVideo(alice, delivery: a, send: send, clip: clip, roster: roster)

        // Drew was offline for Alice's entire receipt. Later text must decrypt
        // even while Drew is still staging the first part.
        let body = "After video \(UUID())"
        sensitive.append(Data(body.utf8))
        let text = try await bob.exchange.sendGroup(.text(body), expected: roster)
        try await bob.sync()
        let firstOpen = try await bob.state()
        XCTAssertEqual(firstOpen.history[clip.assetID]?.openedBy, [first])
        for phone in [alice, drew] {
            try await phone.sync()
            let state = try await phone.state()
            XCTAssertTrue(state.history.values.contains { $0.group?.messageID == text && $0.content == .text(body) })
        }
        let delayed = try await drew.state()
        XCTAssertTrue(delayed.videos.isEmpty && delayed.videoDownloads.values.first == clip.manifest)
        try await drew.sync()
        try await drew.expectVideoDenied(d)
        try await checkSavedVideo(drew, delivery: d, send: send, clip: clip, roster: roster)
        try await bob.sync()
        let bothOpened = try await bob.state()
        XCTAssertEqual(bothOpened.history[clip.assetID]?.openedBy, [first, later])
        evidence += try await inspect(endpoint, video: send)
    }

    private func checkSavedVideo(_ client: Client, delivery: UUID, send: VideoSend, clip: SealedVideo,
                                 roster: GroupAudience) async throws {
        let received = try await client.state()
        let item = try XCTUnwrap(received.history.values.first { $0.group?.messageID == send.messageID })
        XCTAssertTrue(item.isUnread)
        XCTAssertNil(item.deadline)
        XCTAssertEqual(item.policy, roster.policy)
        var now = Date()
        let descriptor = try XCTUnwrap(received.video(for: item.id, in: .group(roster.id), now: now))
        XCTAssertTrue(descriptor.deliveryID == delivery && descriptor.manifest == clip.manifest && descriptor.key == clip.key)
        XCTAssertTrue(descriptor.hasAudio && descriptor.quality == .hd60 && descriptor.playback == .loop)
        let thread = try await client.vault.inspect { state, vault in
            VerifiedThread(for: .group(roster.id), state: state, vault: vault)
        }
        let viewer = Viewer(vault: client.vault, wall: { now }, monotonic: { .now })
        defer { viewer.setActive(false) }
        viewer.update(thread, deadline: nil)
        try await viewer.openVideo(item.id, now: now)
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        XCTAssertNotNil(player.layer.player?.currentItem)
        let opened = try await client.state()
        XCTAssertEqual(opened.history[item.id]?.deadline, now + 3600)
        // The headless player has no surface. Stand in for the visible-frame
        // callback here. VideoViewerTests exercises the mounted player layer.
        try await client.vault.transaction { [now] state in
            state.noteSnapDisplayed(item.id, at: now)
            XCTAssertNotNil(state.pendingOpens?[item.id])
        }
        try await client.sync()
        now += 3600
        try await viewer.sweep()
        XCTAssertNil(viewer.video)
        let expired = try await client.state()
        XCTAssertTrue(expired.history[item.id] == nil && expired.videos[item.id] == nil && expired.videoAssets[item.id] == nil)
        let path = try client.vault.videoFiles.committed.appending(path: item.id.uuidString)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    /// Returns the delivery that will tell the author who opened the snap.
    @discardableResult
    private func checkViews(_ client: Client, in id: UUID, text: UUID, body: String, policy: ChatPolicy,
                            replay: UUID, size: CGSize) async throws -> UUID {
        let thread = try await client.vault.inspect { state, vault in
            VerifiedThread(for: .group(id), state: state, vault: vault)
        }
        let row = try XCTUnwrap(thread?.items.first { $0.group?.messageID == text })
        XCTAssertTrue(row.content == .text(body) && row.author == policy.author && row.isUnread)
        XCTAssertEqual(row.policy, policy)
        XCTAssertNil(row.deadline)
        let item = try XCTUnwrap(thread?.items.first { $0.group?.messageID == replay })
        let viewer = Viewer(vault: client.vault)
        viewer.update(thread, deadline: nil)
        defer { viewer.setActive(false) }
        let marked = try await viewer.markSeen(row.id, in: .group(id))
        XCTAssertTrue(marked)
        let opened = try await client.state().history[row.id]
        XCTAssertEqual(opened?.deadline, try XCTUnwrap(opened?.seenAt) + 3600)
        let image = try await viewer.open(item.id, now: Date())
        XCTAssertEqual(CGSize(width: image.width, height: image.height), size)
        // Only a snap that appeared on the screen was opened.
        let hidden = try await client.state()
        XCTAssertNil(hidden.pendingOpens?[item.id])
        viewer.didDisplay()
        try await client.vault.waitForOpenReceipt(item.id)
        let shown = try await client.state()
        viewer.dismiss()
        let second = try viewer.replay()
        XCTAssertEqual(CGSize(width: second.width, height: second.height), size)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replay())
        return try XCTUnwrap(shown.pendingOpens?[item.id]?.deliveryID)
    }

    private func photo(_ color: UIColor, size: CGSize) throws -> SealedPhoto {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let bytes = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 1) {
            color.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        }
        return try PhotoCodec.prepare(bytes)
    }

    // Video bytes stay in R2. The disposable probe reports their lengths and
    // hashes alongside the routing tables, packets and photo ciphertext.
    // `marks` is how many packets of delivery and read marks wait for each person.
    private func inspect(_ endpoint: URL, packets: [UUID] = [], photos: [UUID: SealedPhoto] = [:],
                         group: UUID? = nil, recipients: Set<UUID> = [], members: Int = 3,
                         verificationPeer: UUID? = nil, timer: UUID? = nil, video: VideoSend? = nil,
                         reserved: VideoSend? = nil, parts: [VideoManifest.Part]? = nil, marks: [UUID: Int] = [:],
                         line: UInt = #line) async throws -> [Data] {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, _) = try await session.data(from: endpoint.appending(path: "inspection"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let objects = try XCTUnwrap(json["objects"] as? [String: String])
        let controls = try XCTUnwrap(json["controls"] as? [String])
        let queues = try XCTUnwrap(json["queues"] as? [String: [[String: Any]]])
        let directory = try XCTUnwrap(json["directory"] as? [String: [[String: Any]]])
        // Include nested JSON (such as a serialized reservation) in the scan.
        let routing = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\\", with: "")
        for field in ["quality", "hasAudio", "durationMS", "playback", "retention", "mediaType", "codec",
                      "dynamicRange", "width", "height", "fps", "bitRate", "audioCodec", "audioBitRate",
                      "caption", "takesSaveNotices", "reaction", "emoji", "notice", "notices", "savedConfirmed",
                      "marks", "stage", "seen", "delivered", "drawing", "username", "nickname"] {
            XCTAssertFalse(routing.contains("\"\(field)\""), "Plaintext media field in relay storage")
        }
        if let send = reserved ?? video {
            try checkReservation(of: send, admitted: reserved == nil, in: directory)
        }
        if let video {
            // Spent group grants persist for retries during the subsequent direct exchange.
            let uploadID = try XCTUnwrap(video.uploadID).relayID
            let grants = try XCTUnwrap(directory["video_grants"]).filter { $0["uploadID"] as? String == uploadID }
            XCTAssertEqual(grants.count, video.copies.count)
            for copy in video.copies {
                let grant = try XCTUnwrap(grants.first { $0["deliveryID"] as? String == copy.deliveryID.relayID })
                XCTAssertTrue(grant["recipient"] as? String == copy.peer.id.relayID)
                XCTAssertTrue(grant["actor"] as? String == video.sender.id.relayID)
                let expected = recipients.contains(copy.peer.id) ? "published" : "spent"
                XCTAssertEqual(grant["state"] as? String, expected)
            }
        }
        if let parts {
            // The previous upload may still be awaiting its deletion alarm. The
            // wrapper checks that all prefixes and delete jobs eventually disappear.
            let pending = try XCTUnwrap(directory["video_deletes"]).compactMap { $0["prefix"] as? String }
            let binaries = try XCTUnwrap(json["videoParts"] as? [String: [String: Any]]).filter { key, _ in
                !pending.contains { key.hasPrefix($0 + "/") }
            }
            XCTAssertEqual(binaries.count, parts.count)
            if !parts.isEmpty {
                let uploadCopies = Set(binaries.keys.map { $0.split(separator: "/").dropLast().joined(separator: "/") }).count
                XCTAssertEqual(uploadCopies, 1)
                let uploads = try XCTUnwrap(directory["video_uploads"]).filter { $0["state"] as? String != "spent" }
                XCTAssertEqual(uploads.count, 1)
                let upload = try XCTUnwrap(uploads.first)
                if let video {
                    XCTAssertTrue(upload["uploadID"] as? String == video.uploadID?.relayID)
                    XCTAssertEqual(upload["deadline"] as? Int64, video.deadline)
                }
                let prefix = try XCTUnwrap(upload["prefix"] as? String)
                for part in parts {
                    let object = try XCTUnwrap(binaries[prefix + "/\(part.index)"])
                    XCTAssertEqual(object["size"] as? Int, part.size)
                    XCTAssertTrue(object["digest"] as? String == part.digest.base64EncodedString())
                }
            }
        }
        let decoded = try objects.mapValues { try XCTUnwrap(Data(base64Encoded: $0)) }
        var messages = packets + photos.keys
        // A direct inbox row carries the delivery ID. A group receipt carries the shared message ID.
        let videoID = video?.batch == nil ? video?.copies.first?.deliveryID : video?.messageID
        if let videoID, !recipients.isEmpty { messages.append(videoID) }
        let copies = group == nil ? 1 : recipients.count
        XCTAssertEqual(objects.count, (messages.count + photos.count) * copies + marks.values.reduce(0, +), line: line)
        var seen: [UUID: Set<String>] = [:]
        var unnamed: [String: Int] = [:]
        var sealed = Set<Data>()
        for (recipient, rows) in queues {
            for row in rows where row["state"] as? String == "ready" {
                let delivery = try XCTUnwrap((row["id"] as? String).flatMap(UUID.init(uuidString:)))
                // Only the phone that sent marks knows their delivery ID. The relay sees one more sealed
                // packet between two people, without a group or an attachment.
                if group == nil ? !messages.contains(delivery) : row["receipt"] is NSNull {
                    XCTAssertTrue(row["receipt"] is NSNull && row["attachmentID"] is NSNull && row["videoUploadID"] is NSNull,
                                  line: line)
                    let prefix = try XCTUnwrap(row["prefix"] as? String)
                    let packet = try XCTUnwrap(decoded[prefix + "/packet"])
                    XCTAssertFalse(packet.isEmpty)
                    XCTAssertTrue(sealed.insert(packet).inserted)
                    XCTAssertNil(decoded[prefix + "/attachment"])
                    unnamed[recipient, default: 0] += 1
                    continue
                }
                let message: UUID
                if let group {
                    let value = try XCTUnwrap(row["receipt"] as? String)
                    let receipt = try JSONDecoder().decode(GroupReceipt.self, from: Data(value.utf8))
                    XCTAssertTrue(receipt.groupID == group && receipt.deliveryID == delivery)
                    XCTAssertTrue(receipt.recipient.id.relayID == recipient)
                    XCTAssertTrue(receipt.verificationPeer == verificationPeer?.relayID)
                    message = receipt.messageID
                } else {
                    XCTAssertTrue(row["receipt"] is NSNull)
                    message = delivery
                }
                XCTAssertTrue(messages.contains(message))
                XCTAssertTrue(seen[message, default: []].insert(recipient).inserted)
                let prefix = try XCTUnwrap(row["prefix"] as? String)
                let packet = try XCTUnwrap(decoded[prefix + "/packet"])
                XCTAssertFalse(packet.isEmpty)
                XCTAssertTrue(sealed.insert(packet).inserted)
                let isVideo = videoID == message
                XCTAssertEqual(row["attachmentID"] is String, photos[message] != nil || isVideo)
                if isVideo, let video {
                    XCTAssertTrue(row["videoUploadID"] as? String == video.uploadID?.relayID)
                    XCTAssertTrue(video.copies.contains { $0.peer.id.relayID == recipient && $0.deliveryID == delivery })
                    try checkDigest(of: packet, in: row, send: video, delivery: delivery, recipient: recipient,
                                    directory: directory)
                }
                XCTAssertTrue(decoded[prefix + "/attachment"] == photos[message]?.ciphertext)
            }
        }
        XCTAssertEqual(unnamed, Dictionary(uniqueKeysWithValues: marks.map { ($0.key.relayID, $0.value) }), line: line)
        for message in messages {
            XCTAssertEqual(seen[message]?.count, copies)
            if group != nil { XCTAssertTrue(seen[message] == Set(recipients.map(\.relayID))) }
        }
        if let group {
            XCTAssertTrue(directory["groups"]?.first?["id"] as? String == group.relayID)
            XCTAssertEqual(directory["group_members"]?.count, members)
            XCTAssertFalse(try XCTUnwrap(directory["group_changes"]).isEmpty)
            XCTAssertFalse(try XCTUnwrap(directory["sends"]).isEmpty)
            let admitted = try XCTUnwrap(directory["group_batches"]).compactMap { $0["messageID"] as? String }
            XCTAssertTrue(messages.allSatisfy { admitted.contains($0.relayID) })
            XCTAssertEqual(controls.count, (members - 1) * (timer == nil ? 1 : 2))
            if let timer {
                XCTAssertTrue(admitted.contains(timer.relayID))
                XCTAssertEqual(directory["group_settings"]?.count, members - 1)
            }
        }
        return [bytes] + decoded.values + (try controls.map { try XCTUnwrap(Data(base64Encoded: $0)) })
    }
    private func upload(of send: VideoSend, in directory: [String: [[String: Any]]]) throws -> (row: [String: Any], request: [String: Any]) {
        let id = try XCTUnwrap(send.uploadID).relayID
        let row = try XCTUnwrap(directory["video_uploads"]?.first { $0["uploadID"] as? String == id })
        let text = try XCTUnwrap(row["request"] as? String)
        return (row, try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]))
    }

    /// Packets are sealed only after the upload, so the reservation can't have their digests. Until the
    /// commit, nothing about this send may be admitted.
    private func checkReservation(of send: VideoSend, admitted: Bool, in directory: [String: [[String: Any]]]) throws {
        let (row, request) = try upload(of: send, in: directory)
        if let batch = send.batch {
            XCTAssertEqual(Set(request.keys), ["manifest", "batch"])
            let entries = try XCTUnwrap((request["batch"] as? [String: Any])?["entries"] as? [[String: Any]])
            XCTAssertTrue(entries.compactMap { $0["deliveryID"] as? String } == batch.entries.map(\.deliveryID.relayID))
            for entry in entries { XCTAssertEqual(Set(entry.keys), ["recipient", "deliveryID"]) }
        } else {
            XCTAssertEqual(Set(request.keys), ["manifest", "messageID", "deliveryID", "recipient", "expiresAt"])
        }
        guard !admitted else { return }
        XCTAssertEqual(row["state"] as? String, "open")
        let deliveries = Set(send.copies.map(\.deliveryID.relayID)), message = send.messageID.relayID
        XCTAssertFalse(try XCTUnwrap(directory["video_grants"]).contains { deliveries.contains($0["deliveryID"] as? String ?? "") })
        XCTAssertFalse(try XCTUnwrap(directory["sends"]).contains { deliveries.contains($0["id"] as? String ?? "") })
        XCTAssertFalse(try XCTUnwrap(directory["group_batches"]).contains { $0["messageID"] as? String == message })
    }

    /// The digest that came with the commit is that of the packet in this inbox, everywhere the relay keeps it.
    private func checkDigest(of packet: Data, in row: [String: Any], send: VideoSend, delivery: UUID, recipient: String,
                             directory: [String: [[String: Any]]]) throws {
        let request = try upload(of: send, in: directory).request
        let manifest = try JSONDecoder().decode(VideoManifest.self, from:
            JSONSerialization.data(withJSONObject: XCTUnwrap(request["manifest"])))
        var envelope = Envelope(deliveryID: delivery.relayID, recipient: recipient, expiresAt: send.expiresAt,
                                kind: try XCTUnwrap(row["kind"] as? UInt8), packet: packet,
                                attachmentID: manifest.attachmentID.relayID, ciphertext: nil, sender: nil)
        envelope.videoManifest = manifest
        let digest = try envelope.digest(sender: send.sender.id).base64EncodedString()
        let scoped = "video:" + (try XCTUnwrap(send.uploadID)).relayID + ":" + digest
        let grant = try XCTUnwrap(directory["video_grants"]?.first { $0["deliveryID"] as? String == delivery.relayID })
        XCTAssertTrue(grant["digest"] as? String == scoped && row["digest"] as? String == scoped)
        guard send.batch != nil else { return }
        let admission = try XCTUnwrap(directory["group_batches"]?.first { $0["messageID"] as? String == send.messageID.relayID })
        for text in [admission["manifest"], row["receipt"]] {
            let text = try XCTUnwrap(text as? String)
            XCTAssertTrue(text.contains(digest), "The relay kept another digest for this packet")
        }
    }
}
