import CryptoKit
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class IntegrationTests: XCTestCase {
    private struct Fixture: Decodable {
        let endpoint: URL
        let aliceInvite: Data
        let bobInvite: Data
        let caseyInvite: Data
        let drewInvite: Data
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
                                    "Expected local Wrangler and four disposable invitations")
        try FileManager.default.removeItem(at: file)
        let endpoint = fixture.endpoint
        guard endpoint.scheme == "http", endpoint.host == "127.0.0.1", endpoint.port != nil else {
            return XCTFail("Expected local Wrangler")
        }
        try await checkDirectRoundTrip(fixture)
        try await checkGroupRoundTrip(fixture)
        for name in ["worker.log", "debug.log", "xcode.log"] {
            let log = try Data(contentsOf: root.appending(path: name))
            XCTAssertFalse(log.isEmpty)
            evidence.append(log)
        }
        sensitive += [fixture.aliceInvite, fixture.bobInvite, fixture.caseyInvite, fixture.drewInvite]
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
            let patterns = [value, Data(encoded.utf8), Data(escaped.utf8)]
            return evidence.contains { data in patterns.contains { data.range(of: $0) != nil } }
        }
        XCTAssertTrue(sensitiveMatches.isEmpty)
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
                a = try await alice.pairing.enroll(invite: fixture.aliceInvite)
                b = try await bob.pairing.enroll(invite: fixture.bobInvite)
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
            viewer.dismiss()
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
        let caseyID = try await casey.pairing.enroll(invite: fixture.caseyInvite).id
        let drewID = try await drew.pairing.enroll(invite: fixture.drewInvite).id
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

        let bob = try Client(bobNamespace, endpoint)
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

    // The private probe returns the full tables (including serialized receipts),
    // the R2 objects and the sealed control packets for a second, decoded scan.
    private func inspect(_ endpoint: URL, packets: [UUID] = [], photos: [UUID: SealedPhoto] = [:],
                         group: UUID? = nil, recipients: Set<UUID> = [], members: Int = 3,
                         verificationPeer: UUID? = nil, timer: UUID? = nil) async throws -> [Data] {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, _) = try await session.data(from: endpoint.appending(path: "inspection"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let objects = try XCTUnwrap(json["objects"] as? [String: String])
        let controls = try XCTUnwrap(json["controls"] as? [String])
        let queues = try XCTUnwrap(json["queues"] as? [String: [[String: Any]]])
        let directory = try XCTUnwrap(json["directory"] as? [String: [[String: Any]]])
        let decoded = try objects.mapValues { try XCTUnwrap(Data(base64Encoded: $0)) }
        let messages = packets + photos.keys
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
                XCTAssertEqual(row["attachmentID"] is String, photos[message] != nil)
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
