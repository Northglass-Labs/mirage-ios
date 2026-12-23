import AVFoundation
import CryptoKit
import UIKit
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

        init(_ id: UUID, _ endpoint: URL) throws {
            let relay = try Relay(base: endpoint)
            vault = try Vault(namespace: id)
            pairing = Pairing(vault: vault, relay: relay)
            exchange = Exchange(vault: vault, relay: relay)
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
        try await exerciseFriendLink(fixture)
        for name in ["worker.log", "debug.log", "xcode.log"] {
            let log = try Data(contentsOf: root.appending(path: name))
            XCTAssertFalse(log.isEmpty)
            evidence.append(log)
        }
        for id in namespaces {
            let device = try XCTUnwrap(DeviceKey(account: id.uuidString).load())
            sensitive.append(device.withUnsafeBytes { Data($0) })
        }
        for photo in photos {
            let box = try AES.GCM.SealedBox(combined: photo.ciphertext)
            sensitive += [photo.key, try AES.GCM.open(box, using: SymmetricKey(data: photo.key))]
        }
        let sensitiveMatches = sensitive.filter { value in
            let encoded = value.base64EncodedString()
            let escaped = encoded.replacingOccurrences(of: "/", with: "\\/")
            let urlSafe = encoded.replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let patterns = [value, Data(encoded.utf8), Data(escaped.utf8), Data(urlSafe.utf8)]
            return evidence.contains { data in patterns.contains { data.range(of: $0) != nil } }
        }
        XCTAssertTrue(sensitiveMatches.isEmpty)
    }

    private struct Listing: Decodable {
        struct Entry: Decodable { let sender: UUID, deliveryID: UUID, hasAttachment: Bool }
        let entries: [Entry]
    }

    private func exerciseFriendLink(_ fixture: Fixture) async throws {
        // Casey and Drew have never verified each other, even in the group.
        let endpoint = fixture.endpoint
        let drew = try Client(drewNamespace, endpoint), casey = try Client(caseyNamespace, endpoint)
        let bob = try Client(bobNamespace, endpoint)
        let issuer = try await drew.state().enrolled().card
        let claimant = try await casey.state().enrolled().card
        let other = try await bob.state().enrolled().card
        // Only link creation and preview use the HTTPS origin. Fail closed if either tries I/O.
        let local = try Relay(base: fixture.linkOrigin) { _ in throw Relay.Failure.invalidEndpoint }
        let source = Pairing(vault: drew.vault, relay: local)
        let recipient = Pairing(vault: casey.vault, relay: local)
        let forwarded = Pairing(vault: bob.vault, relay: local)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let name = "Casey \(UUID())", secondName = "Bob \(UUID())", label = "For \(UUID())"
        let url = try await source.issueLink(now: now, label: label)
        let link = try await recipient.previewLink(url, now: now)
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
        evidence += try await inspect(endpoint, packets: [add.deliveryID])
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
        evidence += try await inspect(endpoint, packets: rejected)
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
        XCTAssertEqual(approving.contacts[claimant.id]?.canSend, false)
        try await drew.sync()
        evidence += try await inspect(endpoint, packets: rejected + [acceptance.deliveryID])
        try await casey.sync()
        // Sync uploads the automatic confirmation before returning.
        let client = drew.pairing.relay.authenticated(try approving.enrolled())
        let list = try await client.post(.list, Empty(), as: Listing.self)
        let ack = try XCTUnwrap(list.entries.first { $0.sender == claimant.id })
        XCTAssertFalse(ack.hasAttachment)
        evidence += try await inspect(endpoint, packets: rejected + [ack.deliveryID])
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
            evidence += try await inspect(endpoint, packets: rejected + [text])
            try await to.sync()
            let received = try await to.state()
            XCTAssertTrue(received.history.values.contains {
                $0.peer == author && $0.content == .text(body) && $0.isUnread
            })
            sensitive.append(Data(body.utf8))
        }
        evidence += try await inspect(endpoint, packets: rejected)
        try await checkLinkVideo(endpoint, casey: casey, drew: drew, bob: bob, rejected: rejected)
        sensitive += [link.challenge, cancelled.challenge, spare.challenge, Data(name.utf8),
                      Data(secondName.utf8), Data(label.utf8)]
        for shared in [url, revoked, spareURL] {
            sensitive.append(Data(try XCTUnwrap(shared.fragment).utf8))
        }
    }

    private func checkLinkVideo(_ endpoint: URL, casey: Client, drew: Client, bob: Client,
                                rejected: [UUID]) async throws {
        let sender = try await casey.state()
        let author = try sender.enrolled().card.id
        let recipient = try await drew.state().enrolled()
        let peer = recipient.card.id
        let connection = try XCTUnwrap(sender.contacts[peer])
        XCTAssertTrue(connection.connectedByLink && !connection.comparedLocally)
        XCTAssertFalse(sender.awaitsFriendConfirmation(peer))
        let (clip, metadata, marker) = try await video(casey.vault.videoFiles)
        let message = try await casey.exchange.sendVideo(clip, draft: metadata, to: .direct(peer),
                                                         playback: .once, retention: .once,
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
        evidence += try await inspect(endpoint, packets: rejected, recipients: [peer], video: send, parts: clip.manifest.parts)
        try await bob.expectVideoDenied(delivery)
        for _ in clip.manifest.parts { try await drew.sync() }
        try await drew.expectVideoDenied(delivery)
        evidence += try await inspect(endpoint, packets: rejected, video: send)

        let received = try await drew.state()
        let friend = try XCTUnwrap(received.contacts[author])
        XCTAssertTrue(friend.connectedByLink && !friend.comparedLocally)
        let id = try XCTUnwrap(received.videos.first { $0.value.deliveryID == delivery }?.key)
        let video = try XCTUnwrap(received.video(for: id, in: .direct(author), now: Date()))
        XCTAssertTrue(video.messageID == message && video.manifest == clip.manifest && video.key == clip.key)
        XCTAssertTrue(video.retention == .once && video.playback == .once && video.hasAudio)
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
        XCTAssertThrowsError(try viewer.replayVideo())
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
            delivery = try await alice.exchange.send(first, to: b.id, seconds: 10, retention: .once)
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
            evidence += try await inspect(endpoint, packets: [receipt])
            try await restartedAlice.sync()
            let acknowledged = try await restartedAlice.state()
            let sent = try XCTUnwrap(acknowledged.history.values.first { $0.outgoing && $0.temporaryExpiry != nil })
            XCTAssertEqual(sent.openedBy, [b.id])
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
        evidence += try await inspect(endpoint)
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

        // No creator client runs while the other members verify, set the
        // timer, exchange messages and consume the first recipient's replay.
        let policy = ChatPolicy(duration: .oneHour, revision: 1, author: sender)
        let text: UUID, replay: UUID, staleMessage: UUID
        do {
            let bob = try Client(bobNamespace, endpoint)
            try await bob.sync()
            try await casey.sync()
            try await bob.verify(casey, in: id)
            let pending = try await bob.state()
            XCTAssertThrowsError(try pending.audience(for: id))
            let proof = try XCTUnwrap(pending.groups[id]?.pendingConfirmations.first?.confirmation)
            try await bob.sync()
            evidence += try await inspect(endpoint, packets: [proof.messageID], group: id, recipients: [caseyID],
                                          verificationPeer: caseyID)
            try await casey.sync()
            try await bob.sync()

            let verified = try await bob.state()
            let bobFriends = Inbox(verified).friends.map(\.id)
            XCTAssertFalse(bobFriends.contains(caseyID))
            XCTAssertTrue(verified.canMessage(caseyID, in: .group(id)))
            XCTAssertFalse(verified.canMessage(caseyID, in: .direct(caseyID)))
            do {
                _ = try await bob.exchange.sendText(body, to: caseyID, expectedPolicy: .initial)
                XCTFail("Group verification granted DM access")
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

            // Queue locally and stop Bob before any upload.
            staleMessage = try await bob.exchange.sendGroup(.photo(stale, seconds: 10, retention: .once), expected: roster)
            let queued = try await bob.state()
            XCTAssertNotNil(queued.groupOutbox[staleMessage])
        }

        let beforeRemoval = try await casey.state().history.values.compactMap { $0.group?.messageID }
        let alice = try Client(aliceNamespace, endpoint)
        try await alice.sync()
        try await checkViews(alice, in: id, text: text, body: body, policy: policy, replay: replay, size: size)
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
        XCTAssertThrowsError(try stopped.audience(for: id))
        evidence += try await inspect(endpoint)

        try await drew.sync()
        let joined = try await drew.state()
        XCTAssertEqual(try joined.roster(for: id).policy, policy)
        XCTAssertTrue(joined.history.isEmpty && joined.inbox.isEmpty)
        try await bob.verify(drew, in: id)
        for phone in [bob, drew, bob] { try await phone.sync() }
        let revised = try await bob.state().audience(for: id)
        XCTAssertEqual(Set(revised.members.map(\.id)), [creator, sender, drewID])
        let freshMessage = try await bob.exchange.sendGroup(.text(fresh), expected: revised)
        try await bob.sync()
        evidence += try await inspect(endpoint, packets: [freshMessage], group: id, recipients: [creator, drewID])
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
        try await exerciseVideoExchange(endpoint, bob: &bob, alice: alice, drew: drew, casey: casey, roster: revised)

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
        evidence += try await inspect(endpoint)
        XCTAssertTrue(evidence.allSatisfy { $0.range(of: groupTitleBytes) == nil })
        sensitive += [groupTitleBytes, Data(body.utf8), Data(reply.utf8), Data(fresh.utf8), Data(last.utf8)]
        photos += [shared, stale]
    }

    // A legal MP4 free-space box takes a short, playable fixture across the
    // first part boundary without holding a movie-sized buffer in memory.
    private func video(_ files: VideoFiles) async throws -> (SealedVideo, VideoMetadata, Data) {
        let draft = try await SyntheticScenario.movie(files, quality: .hd60, audio: true)
        let marker = Data(UUID().uuidString.utf8)
        let header: Data
        do {
            let file = try FileHandle(forUpdating: draft.url)
            defer { try? file.close() }
            header = try XCTUnwrap(file.read(upToCount: 48))
            let end = try file.seekToEnd()
            try file.write(contentsOf: Data([0, 64, 0, 0] + "free".utf8))
            try file.seek(toOffset: end + 4_194_304 - UInt64(marker.count))
            try file.write(contentsOf: marker)
        }
        let sealed = try files.sealRecording(file: draft.url, id: UUID())
        XCTAssertEqual(sealed.manifest.parts.count, 2)
        // The probe matches each stored binary to this ciphertext by size and digest.
        let privateBytes = [sealed.key, header, marker]
        for part in sealed.manifest.parts {
            let bytes = try VideoParts.ciphertext(part, assetID: sealed.assetID, in: files.staging)
            XCTAssertTrue(privateBytes.allSatisfy { bytes.range(of: $0) == nil })
        }
        sensitive += privateBytes
        let metadata = VideoMetadata(quality: draft.quality, durationMS: draft.durationMS, hasAudio: draft.hasAudio)
        return (sealed, metadata, marker)
    }

    private func exerciseVideoExchange(_ endpoint: URL, bob: inout Client, alice: Client, drew: Client,
                                       casey: Client, roster: GroupAudience) async throws {
        let first = try await alice.state().enrolled().card.id
        let later = try await drew.state().enrolled().card.id
        let (clip, metadata, _) = try await video(bob.vault.videoFiles)
        let parts = clip.manifest.parts
        let message = try await bob.exchange.sendVideo(clip, draft: metadata, to: .group(roster.id),
                                                        playback: .loop, retention: .saved,
                                                        expectedPolicy: roster.policy, audience: roster)
        evidence += try await inspect(endpoint, parts: [])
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
        evidence += try await inspect(endpoint, parts: [try XCTUnwrap(parts.first)])

        // Relaunch with only the first part in R2. Resume the same reservation,
        // then publish a separate Signal packet to each current member.
        bob = try Client(bobNamespace, endpoint)
        try await bob.sync()
        let resumed = try await bob.state().videoOutbox[clip.assetID]
        XCTAssertTrue(resumed?.uploadID == send.uploadID && resumed?.lastPart == 1)
        try await bob.sync()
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
        evidence += try await inspect(endpoint, group: roster.id, recipients: [later], video: send, parts: parts)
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

    private func checkViews(_ client: Client, in id: UUID, text: UUID, body: String, policy: ChatPolicy,
                            replay: UUID, size: CGSize) async throws {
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
        viewer.dismiss()
        let second = try viewer.replay()
        XCTAssertEqual(CGSize(width: second.width, height: second.height), size)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replay())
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
    private func inspect(_ endpoint: URL, packets: [UUID] = [], photos: [UUID: SealedPhoto] = [:],
                         group: UUID? = nil, recipients: Set<UUID> = [], members: Int = 3,
                         verificationPeer: UUID? = nil, timer: UUID? = nil, video: VideoSend? = nil,
                         parts: [VideoManifest.Part]? = nil) async throws -> [Data] {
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
                      "dynamicRange", "width", "height", "fps", "bitRate", "audioCodec", "audioBitRate"] {
            XCTAssertFalse(routing.contains("\"\(field)\""), "Plaintext video field in relay storage")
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
        XCTAssertEqual(objects.count, (messages.count + photos.count) * copies)
        var seen: [UUID: Set<String>] = [:]
        var sealed = Set<Data>()
        for (recipient, rows) in queues {
            for row in rows where row["state"] as? String == "ready" {
                let delivery = try XCTUnwrap((row["id"] as? String).flatMap(UUID.init(uuidString:)))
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
                }
                XCTAssertTrue(decoded[prefix + "/attachment"] == photos[message]?.ciphertext)
            }
        }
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
}
