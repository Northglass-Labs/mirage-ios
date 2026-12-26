import SignalKit
import Synchronization
import UIKit
import XCTest
@testable import Mirage

// The group fixture supplies enrolled devices and one-time bundles. This inbox
// controls packet order, list metadata and dropped responses for direct sync.
private actor FriendInbox {
    private var messages: [Envelope] = []
    private var legacy: Set<String> = []
    private var failures: Set<String> = []
    private var capacity = 100
    private var bundles = RelayBundles()
    private(set) var fetched: [String] = []
    private(set) var acknowledged: [String] = []
    private(set) var uploads: [Data] = []
    /// The groups that still notify, or nil once everything does.
    private(set) var mutes: [[String]?] = []

    func add(_ envelope: Envelope, legacy: Bool = false) {
        messages.append(envelope)
        if legacy { self.legacy.insert(envelope.deliveryID) }
    }

    func fail(_ route: String) { failures.insert(route) }
    func limit(_ availableSlots: Int) { capacity = availableSlots }
    func reverse() { messages.reverse() }
    func expire(at date: Date) {
        messages.removeAll { $0.expiresAt <= Int64(date.timeIntervalSince1970 * 1000) }
    }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
        let device = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let id = body["deliveryID"] as? String
        switch request.url?.lastPathComponent {
        case "count": return (200, Data(#"{"count":12}"#.utf8))
        case "publish": return (try bundles.publish(data, by: device), Data())
        case "group-list":
            if failures.remove("groups") != nil { return (503, Data()) }
            return (200, Data(#"{"entries":[],"capacity":16}"#.utf8))
        case "send":
            uploads.append(data)
            if failures.remove("beforeStore") != nil { throw URLError(.timedOut) }
            if failures.remove("conflict") != nil { return (409, Data()) }
            if !messages.contains(where: { $0.deliveryID == id }) {
                let recipient = try XCTUnwrap(body["recipient"] as? String)
                if messages.filter({ $0.recipient == recipient }).count >= capacity { return (429, Data()) }
                var row = body
                row["sender"] = device
                add(try JSONDecoder().decode(Envelope.self, from: JSONSerialization.data(withJSONObject: row)))
            }
            if failures.remove("send") != nil { throw URLError(.timedOut) }
        case "list":
            let start = body["cursor"] as? Int ?? 0
            let rows = messages.filter { $0.recipient == device }.dropFirst(start)
            let page = try rows.prefix(4).map { item -> [String: Any] in
                var row: [String: Any] = ["deliveryID": item.deliveryID, "sender": try XCTUnwrap(item.sender),
                                          "expiresAt": item.expiresAt]
                if !legacy.contains(item.deliveryID) { row["hasAttachment"] = item.attachmentID != nil }
                return row
            }
            var result: [String: Any] = ["entries": page]
            if rows.count > page.count { result["cursor"] = start + page.count }
            return (200, try JSONSerialization.data(withJSONObject: result))
        case "fetch":
            let item = try XCTUnwrap(messages.first { $0.deliveryID == id && $0.recipient == device })
            fetched.append(item.deliveryID)
            return (200, try JSONEncoder().encode(item))
        case "ack":
            acknowledged.append(try XCTUnwrap(id))
            if failures.remove("ack") != nil { throw URLError(.timedOut) }
            messages.removeAll { $0.deliveryID == id && $0.recipient == device }
        case "mute":
            let muted = try XCTUnwrap(body["muted"] as? Bool)
            XCTAssertEqual(Set(body.keys), muted ? ["id", "muted", "groups"] : ["id", "muted"])
            mutes.append(muted ? try XCTUnwrap(body["groups"] as? [String]) : nil)
        default: throw URLError(.badURL)
        }
        return (204, Data())
    }
}

@MainActor
final class FriendExchangeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let inbox = FriendInbox()
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func pairing(_ phone: GroupPhone) -> Pairing { Pairing(vault: phone.vault, relay: phone.relay) }

    /// Returns when the first wait ends.
    @discardableResult
    private func sync(_ phone: GroupPhone, vault: Vault? = nil, date: Date = Date(),
                      fetching: @escaping @Sendable () async throws -> Void = {}) async throws -> Date? {
        let relay = try Relay(base: phone.relay.base) { [inbox] request in
            if request.url?.lastPathComponent == "fetch" { try await fetching() }
            return try await inbox.respond(request)
        }
        let result = try await Exchange(vault: vault ?? phone.vault, relay: relay).syncAll(now: date)
        if let failure = result.failure { throw failure }
        return result.resend
    }

    private func request(_ issuer: GroupPhone, _ requester: GroupPhone) async throws -> FriendDelivery {
        let url = try await pairing(issuer).issueLink(now: now)
        let link = try await pairing(requester).previewLink(url, now: now)
        try await pairing(requester).request(link, name: "Avery")
        let state = try await requester.state()
        return try XCTUnwrap(state.friendOutbox.values.first)
    }

    private func envelope(_ item: FriendDelivery) -> Envelope {
        Envelope(deliveryID: item.deliveryID.relayID, recipient: item.peer.id.relayID, expiresAt: item.expiresAt,
                 kind: item.packet.kind, packet: item.packet.bytes, attachmentID: nil, ciphertext: nil,
                 sender: item.owner.id.relayID)
    }

    func testUnknownPacketBudget() async throws {
        let (friend, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        func junk(media: Bool = false) -> Envelope {
            Envelope(deliveryID: UUID().relayID, recipient: issuer.id.relayID, expiresAt: now + 86_400_000,
                     kind: 3, packet: Data([1]), attachmentID: media ? UUID().relayID : nil,
                     ciphertext: media ? Data(repeating: 0, count: 30) : nil, sender: UUID().relayID)
        }
        let media = junk(media: true), legacy = junk()
        await inbox.add(media)
        await inbox.add(legacy, legacy: true)
        let noise = (0..<8).map { _ in junk() }
        for item in noise { await inbox.add(item) }
        await inbox.fail("groups")
        do { try await sync(issuer); XCTFail("The groups are unknown") } catch Relay.Failure.status(503) {}
        let withoutInvite = await inbox.fetched
        XCTAssertTrue(withoutInvite.isEmpty)

        let add = try await request(issuer, requester)
        await inbox.add(envelope(add))
        let chat = try await friend.exchange.sendText("Priority", to: issuer.id, expectedPolicy: .initial)
        try await sync(friend)
        try await sync(issuer)
        let fetched = await inbox.fetched
        XCTAssertEqual(fetched.first, chat.relayID)
        let fetchedUnknown = fetched.filter { $0 != chat.relayID }
        XCTAssertEqual(fetchedUnknown.count, 8)
        XCTAssertEqual(fetchedUnknown, noise.map(\.deliveryID))
        let first = try await issuer.state()
        XCTAssertEqual(first.history.values.map(\.content), [.text("Priority")])
        XCTAssertNil(first.contacts[requester.id])
        XCTAssertEqual(first.contacts.count, 1)

        try await sync(issuer, vault: Vault(namespace: issuer.namespace))
        let all = await inbox.fetched
        XCTAssertFalse(all.contains(media.deliveryID))
        XCTAssertFalse(all.contains(legacy.deliveryID))
        XCTAssertEqual(all.last, add.deliveryID.relayID)
        let next = try await issuer.state()
        XCTAssertEqual(next.pendingFriendRequests?[add.requestID]?.name, "Avery")
        XCTAssertEqual(next.contacts[requester.id]?.canSend, false)
        // What turned out not to be a request is gone. Anyone may still use the link, so nobody is muted.
        let acks = await inbox.acknowledged, mutes = await inbox.mutes
        XCTAssertEqual(acks, [chat.relayID] + noise.map(\.deliveryID) + [add.deliveryID.relayID])
        XCTAssertTrue(mutes.isEmpty)
    }

    func testUnknownVideosAreExcludedFromPacketOnlyFriendScan() async throws {
        let (_, issuer, _, _) = try await GroupMailbox().phones(namespaces)
        _ = try await pairing(issuer).issueLink(now: now)
        func video(omitAttachmentID: Bool = false) -> Envelope {
            let manifest = VideoManifest(parts: [.init(index: 0, size: 29, digest: Data(count: 32))])
            return Envelope(deliveryID: UUID().relayID, recipient: issuer.id.relayID, expiresAt: now + 86_400_000,
                            kind: 3, packet: Data([1]), attachmentID: omitAttachmentID ? nil : manifest.attachmentID.relayID,
                            ciphertext: nil, sender: UUID().relayID, videoManifest: manifest)
        }
        await inbox.add(video())
        await inbox.add(video(), legacy: true)
        // A false flag and a manifest without an attachment ID are also not a request.
        let disguised = video(omitAttachmentID: true)
        await inbox.add(disguised)
        try await sync(issuer)
        let fetched = await inbox.fetched
        let acknowledged = await inbox.acknowledged
        XCTAssertEqual(fetched, [disguised.deliveryID])
        XCTAssertTrue(acknowledged.isEmpty)
        let state = try await issuer.state()
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
        XCTAssertTrue(state.hasOpenFriendInvite(now: now))
    }

    func testCancelledClaimantRemainsPinnedButSharesUnknownPacketBudget() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let first = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        let pending = try await issuer.state()
        let review = try XCTUnwrap(pending.pendingFriendRequests?[first.requestID]?.reviewID)
        try await pairing(issuer).cancelLink(id: review, now: now)
        func noise(media: Bool = false) -> Envelope {
            Envelope(deliveryID: UUID().relayID, recipient: issuer.id.relayID, expiresAt: now + 86_400_000,
                     kind: 2, packet: Data([1]), attachmentID: media ? UUID().relayID : nil,
                     ciphertext: media ? Data(repeating: 0, count: 30) : nil, sender: requester.id.relayID)
        }
        let media = noise(media: true), legacy = noise()
        await inbox.add(media, legacy: true)
        await inbox.add(legacy, legacy: true)
        let junk = (0..<8).map { _ in noise() }
        for row in junk { await inbox.add(row) }
        let fresh = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        let fetched = await inbox.fetched
        XCTAssertEqual(fetched, [first.deliveryID.relayID] + junk.map(\.deliveryID))
        let waiting = try await issuer.state()
        XCTAssertEqual(waiting.contacts[requester.id]?.suspensionGeneration,
                       pending.contacts[requester.id]?.suspensionGeneration)
        XCTAssertNil(waiting.pendingFriendRequests?[fresh.requestID])
        try await sync(issuer, vault: Vault(namespace: issuer.namespace))
        let next = try await issuer.state()
        XCTAssertEqual(next.pendingFriendRequests?[fresh.requestID]?.requester, requester.card)
        let all = await inbox.fetched
        XCTAssertFalse(all.contains(media.deliveryID) || all.contains(legacy.deliveryID))
    }

    func testUnsolicitedSignalChatDoesNotUseTheInvitationOrConsumeAPrekey() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        let sender = try await requester.state()
        let engine = SignalEngine(id: requester.id, records: sender.records, pins: [issuer.id: issuer.card.identityKey])
        let id = UUID(), stamp = now
        let chat = ChatPacket(version: 1, deliveryID: id, senderID: requester.id, recipientID: issuer.id,
                              issuedAt: stamp, expiresAt: stamp + 86_400_000,
                              payload: .text(body: "Unsolicited", policy: .initial))
        let packet = try engine.seal(JSONEncoder().encode(chat), to: issuer.id)
        await inbox.add(Envelope(deliveryID: id.relayID, recipient: issuer.id.relayID, expiresAt: chat.expiresAt,
                                 kind: packet.kind, packet: packet.bytes, attachmentID: nil, ciphertext: nil,
                                 sender: requester.id.relayID))
        try await sync(issuer)
        let state = try await issuer.state()
        XCTAssertTrue(state.history.isEmpty)
        XCTAssertNil(state.contacts[requester.id])
        XCTAssertFalse(state.records.hasSession(with: requester.id))
        XCTAssertTrue(state.hasOpenFriendInvite(now: now))
        await inbox.add(envelope(add))
        try await sync(issuer)
        let accepted = try await issuer.state()
        XCTAssertEqual(accepted.pendingFriendRequests?[add.requestID]?.requester, requester.card)
        let acks = await inbox.acknowledged
        XCTAssertEqual(acks, [id.relayID, add.deliveryID.relayID])
    }

    func testARequestWaitsForSomeoneWithoutRoomWhileAnotherGoesOut() async throws {
        let (_, full, other, requester) = try await GroupMailbox().phones(namespaces)
        for issuer in [full, other] {
            let url = try await pairing(issuer).issueLink(now: now)
            try await pairing(requester).request(pairing(requester).previewLink(url, now: now), name: "Avery")
        }
        await inbox.add(fromStranger(to: full))
        await inbox.limit(1)
        // A wait counts whole milliseconds. From a fraction of one, a quick refusal would look too early.
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up))
        /// How often each of the two was tried, and who still waits.
        func requests(at seconds: Double, next: Int?) async throws -> ([Int], [UUID]) {
            // Throws if this looks like a lost connection.
            let resend = try await sync(requester, date: start + seconds)
            assertClose(resend.map { Int($0.timeIntervalSince(start + seconds)) }, next, "\(seconds)")
            let sent = try await inbox.uploads.map { try JSONDecoder().decode(Envelope.self, from: $0).recipient }
            return ([full, other].map { phone in sent.count { $0 == phone.id.relayID } },
                    try await requester.state().friendOutbox.values.map(\.peer.id))
        }
        for (seconds, tries, next) in [(0.0, 1, 2), (1, 1, 1), (20, 2, 4), (21, 2, 3)] {
            let (made, waiting) = try await requests(at: seconds, next: next)
            XCTAssertEqual(made, [tries, 1], "\(seconds)")
            XCTAssertEqual(waiting, [full.id], "\(seconds)")
        }
        await inbox.limit(2)
        let (made, waiting) = try await requests(at: 40, next: nil)
        XCTAssertEqual(made, [3, 1])
        XCTAssertTrue(waiting.isEmpty)
    }

    // MARK: Strangers

    private func fromStranger(_ sender: UUID = UUID(), to phone: GroupPhone, media: Bool = false) -> Envelope {
        Envelope(deliveryID: UUID().relayID, recipient: phone.id.relayID, expiresAt: now + 86_400_000, kind: 3, packet: Data([1]),
                 attachmentID: media ? UUID().relayID : nil, ciphertext: media ? Data(repeating: 0, count: 30) : nil,
                 sender: sender.relayID)
    }

    func testWhatAStrangerSentIsThrownAwayAndTheyAreMutedForADay() async throws {
        let (_, phone, _, _) = try await GroupMailbox().phones(namespaces)
        let stranger = UUID(), start = Date()
        let text = fromStranger(stranger, to: phone), photo = fromStranger(stranger, to: phone, media: true)
        let legacy = fromStranger(to: phone)
        for item in [text, photo] { await inbox.add(item) }
        await inbox.add(legacy, legacy: true)
        for _ in 1...2 { try await sync(phone, date: start) }
        var acks = await inbox.acknowledged, mutes = await inbox.mutes
        let fetched = await inbox.fetched
        XCTAssertEqual(Set(acks), [text.deliveryID, photo.deliveryID], "An older relay doesn't say enough about the third")
        XCTAssertEqual(fetched, [text.deliveryID], "Nobody downloads a stranger's photo")
        XCTAssertEqual(mutes, [[]])

        try await sync(phone, date: start + 86_300)
        mutes = await inbox.mutes
        XCTAssertEqual(mutes, [[]])
        try await sync(phone, date: start + 86_410)
        mutes = await inbox.mutes
        XCTAssertEqual(mutes, [[], nil])
        acks = await inbox.acknowledged
        XCTAssertEqual(acks.count, 2)
    }

    func testNothingIsThrownAwayUnlessTheGroupsAreKnown() async throws {
        let (_, phone, _, _) = try await GroupMailbox().phones(namespaces)
        let items = [fromStranger(to: phone), fromStranger(to: phone, media: true)]
        for item in items { await inbox.add(item) }
        for _ in 1...2 {
            await inbox.fail("groups")
            do { try await sync(phone); XCTFail("The groups are unknown") } catch Relay.Failure.status(503) {}
        }
        var acks = await inbox.acknowledged
        let fetched = await inbox.fetched, mutes = await inbox.mutes
        XCTAssertTrue(acks.isEmpty && fetched.isEmpty && mutes.isEmpty)
        try await sync(phone)
        acks = await inbox.acknowledged
        XCTAssertEqual(Set(acks), Set(items.map(\.deliveryID)))
    }

    func testALostAcknowledgementOfWhatAStrangerSentIsRepeatedWithoutAnotherFetch() async throws {
        let (_, phone, _, _) = try await GroupMailbox().phones(namespaces)
        let item = fromStranger(to: phone)
        await inbox.add(item)
        await inbox.fail("ack")
        do { try await sync(phone); XCTFail("Lost acknowledgement") } catch URLError.timedOut {}
        try await sync(phone)
        let acks = await inbox.acknowledged, fetched = await inbox.fetched, mutes = await inbox.mutes
        XCTAssertEqual(acks, [item.deliveryID, item.deliveryID])
        XCTAssertEqual(fetched, [item.deliveryID])
        XCTAssertEqual(mutes, [[]])
    }

    // The link was made before this phone's clock went back, so for now it looks unused and unusable.
    func testARequestIsKeptWhileTheClockIsWrong() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer, date: Date() - 360)
        let acks = await inbox.acknowledged, mutes = await inbox.mutes
        XCTAssertTrue(acks.isEmpty && mutes.isEmpty)
        try await sync(issuer)
        let state = try await issuer.state()
        XCTAssertEqual(state.pendingFriendRequests?[add.requestID]?.requester, requester.card)
    }

    // They scanned this phone's card and compared numbers. Its owner is about to do the same.
    func testAComparisonFromSomeoneNotAddedYetIsKept() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        func compare(_ phone: GroupPhone, with peer: GroupPhone) async throws {
            try await pairing(phone).addFriend(peer.card, name: nil)
            let number = try await pairing(phone).fingerprint(for: peer.card).number
            try await pairing(phone).verify(peer.card, proof: .number(number))
        }
        try await compare(requester, with: issuer)
        try await sync(requester)
        for _ in 1...3 { try await sync(issuer) }
        let acks = await inbox.acknowledged, fetched = await inbox.fetched, mutes = await inbox.mutes
        XCTAssertTrue(acks.isEmpty && mutes.isEmpty)
        XCTAssertEqual(fetched.count, 1, "It waits before it's looked at again")
        try await compare(issuer, with: requester)
        try await sync(issuer)
        let state = try await issuer.state()
        XCTAssertEqual(state.contacts[requester.id]?.canSend, true, "And no longer, once they are added")
    }

    /// Its clock was ten hours ahead. One of the two compared numbers, the other wrote to a group.
    func testWhatSomeoneUnknownSentIsLookedAtAgainOnceTheClockIsSetBack() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await pairing(requester).addFriend(issuer.card, name: nil)
        let number = try await pairing(requester).fingerprint(for: issuer.card).number
        try await pairing(requester).verify(issuer.card, proof: .number(number))
        try await sync(requester)
        var text = fromStranger(to: issuer)
        let sender = GroupMember(card: requester.card, period: UUID()), recipient = GroupMember(card: issuer.card, period: UUID())
        text.group = GroupReceipt(groupID: UUID(), revision: 1, sender: GroupParticipant(sender), messageID: UUID(),
                                  expiresAt: text.expiresAt, expectedPolicy: nil, verificationPeer: nil,
                                  recipient: GroupParticipant(recipient), deliveryID: UUID(), digest: Data(count: 32))
        await inbox.add(text)
        let start = Date()
        for (date, expected) in [(start + 36_000, 2), (start + 36_001, 2), (start, 4), (start + 1, 4)] {
            try await sync(issuer, date: date)
            let fetched = await inbox.fetched, acks = await inbox.acknowledged
            XCTAssertEqual(fetched.count, expected, "\(date.timeIntervalSince(start)) s")
            XCTAssertEqual(Set(fetched).count, 2)
            XCTAssertTrue(acks.isEmpty)
        }
    }

    // Added in person, but the numbers aren't compared yet. They already count this phone as a friend.
    func testAFriendWhoIsNotComparedYetIsNoStranger() async throws {
        let (friend, phone, _, _) = try await GroupMailbox().phones(namespaces)
        let known = try await phone.vault.transaction { state in
            defer { state.contacts[friend.id] = Contact(card: friend.card, isFriend: true) }
            return state.contacts[friend.id]
        }
        _ = try await pairing(phone).issueLink(now: now)
        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 1, height: 1))
        _ = try await friend.exchange.sendText("Hello", to: phone.id, expectedPolicy: .initial)
        _ = try await friend.exchange.send(photo, to: phone.id, seconds: nil, retention: .replay)
        try await sync(friend)
        for _ in 1...2 { try await sync(phone) }
        let acks = await inbox.acknowledged, mutes = await inbox.mutes
        XCTAssertTrue(acks.isEmpty && mutes.isEmpty)
        try await phone.vault.transaction { $0.contacts[friend.id] = known }
        try await sync(phone)
        let state = try await phone.state()
        XCTAssertEqual(state.history.count, 2)
    }

    func testANewLinkLetsStrangersRingAgain() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        // Their request came through a link that was cancelled meanwhile.
        _ = try await request(issuer, requester)
        let cancelled = try await issuer.state()
        try await pairing(issuer).cancelLink(id: XCTUnwrap(cancelled.friendInvites?.keys.first), now: now)
        try await sync(requester)
        try await sync(issuer)
        var mutes = await inbox.mutes
        XCTAssertEqual(mutes, [[]])
        let muted = try await issuer.state()
        XCTAssertNil(muted.contacts[requester.id])
        _ = try await pairing(issuer).issueLink(now: now)
        try await sync(issuer)
        mutes = await inbox.mutes
        XCTAssertEqual(mutes, [[], nil])
    }

    func testRemovedFriendsComeBeforeStrangersInTheRelaysLimit() async throws {
        let (friend, phone, _, _) = try await GroupMailbox().phones(namespaces)
        try await pairing(phone).removeFriend(friend.card)
        var state = try await phone.state()
        let strangers = (0..<1_100).map { _ in UUID() }
        for (offset, stranger) in strangers.enumerated() { state.muteStranger(stranger, now: now + Int64(offset)) }
        let silenced = state.silencedPeople
        XCTAssertEqual(silenced.count, 1_000)
        XCTAssertEqual(silenced[friend.id], [])
        XCTAssertEqual(Set(silenced.keys).subtracting([friend.id]), Set(strangers.suffix(999)))
    }

    func testCancelledRequestFromVerifiedFriendLeavesChatUsable() async throws {
        let (friend, issuer, _, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, friend)
        let state = try await issuer.state()
        try await pairing(issuer).cancelLink(id: XCTUnwrap(state.friendInvites?.keys.first), now: now)
        let message = try await friend.exchange.sendText("Still here", to: issuer.id, expectedPolicy: .initial)
        try await sync(friend)
        await inbox.reverse()
        try await sync(issuer)
        let after = try await issuer.state()
        XCTAssertNil(after.pendingFriendRequests?[add.requestID])
        XCTAssertEqual(after.history.values.map(\.content), [.text("Still here")])
        XCTAssertEqual(after.contacts[friend.id]?.comparedLocally, true)
        let acks = await inbox.acknowledged
        XCTAssertEqual(acks, [message.relayID])
    }

    func testOutOfOrderChatAndExactControlRetriesAcrossRestarts() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        await inbox.fail("send")
        do { try await sync(requester); XCTFail("Lost Add response") } catch URLError.timedOut {}
        try await sync(requester, vault: Vault(namespace: requester.namespace))
        let uploads = await inbox.uploads
        XCTAssertEqual(uploads.count, 2)
        XCTAssertEqual(uploads.first, uploads.last)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(uploads.first)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["deliveryID", "recipient", "expiresAt", "kind", "packet", "alert"])
        XCTAssertEqual(body["alert"] as? Bool, true)
        XCTAssertEqual(body["packet"] as? String, add.packet.bytes.base64EncodedString())

        await inbox.fail("ack")
        do { try await sync(issuer); XCTFail("Lost relay acknowledgement") } catch URLError.timedOut {}
        try await sync(issuer, vault: Vault(namespace: issuer.namespace))
        let fetched = await inbox.fetched
        XCTAssertEqual(fetched, [add.deliveryID.relayID])
        let pending = try await issuer.state()
        let review = try XCTUnwrap(pending.pendingFriendRequests?[add.requestID]?.reviewID)
        try await pairing(issuer).decide(review, approve: true)
        try await sync(issuer)
        await inbox.fail("send")
        do { try await sync(requester); XCTFail("Lost confirmation response") } catch URLError.timedOut {}
        let accepted = try await requester.state()
        XCTAssertEqual(accepted.contacts[issuer.id]?.connectedByLink, true)
        let receipt = try XCTUnwrap(accepted.friendOutbox.values.first)
        let waiting = try await issuer.state()
        XCTAssertEqual(waiting.friendWaits?.count, 1, "Not confirmed yet")

        _ = try await requester.exchange.sendText("Hello", to: issuer.id, expectedPolicy: .initial)
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
        _ = try await requester.exchange.send(photo, to: issuer.id, seconds: nil, retention: .replay)
        try await sync(requester, vault: Vault(namespace: requester.namespace))
        let retry = try await inbox.uploads.map { try JSONDecoder().decode(Envelope.self, from: $0) }
            .filter { $0.deliveryID == receipt.deliveryID.relayID }
        XCTAssertEqual(retry.map(\.packet), [receipt.packet.bytes, receipt.packet.bytes])
        XCTAssertEqual(retry.map(\.expiresAt), [receipt.expiresAt, receipt.expiresAt])
        await inbox.reverse()
        try await sync(issuer)
        let linked = try await issuer.state()
        XCTAssertEqual(linked.contacts[requester.id]?.connectedByLink, true)
        XCTAssertEqual(linked.contacts[requester.id]?.comparedLocally, false)
        XCTAssertTrue(linked.friendWaits?.isEmpty == true)
        XCTAssertEqual(linked.history.count, 2)
        XCTAssertTrue(linked.history.values.contains { $0.content == .text("Hello") })
        XCTAssertEqual(linked.inbox.first?.snap.digest, photo.digest)
    }

    func testRetriedConfirmationTakesLastSlotBeforeDependentChat() async throws {
        try await retryConfirmation(dropRetry: false)
    }

    func testRepeatedConfirmationTimeoutKeepsDependentChatQueued() async throws {
        try await retryConfirmation(dropRetry: true)
    }

    private func retryConfirmation(dropRetry: Bool) async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        let pending = try await issuer.state()
        let review = try XCTUnwrap(pending.pendingFriendRequests?[add.requestID]?.reviewID)
        try await pairing(issuer).decide(review, approve: true)
        try await sync(issuer)

        await inbox.limit(1)
        await inbox.fail("beforeStore")
        do { try await sync(requester); XCTFail("Confirmation never reached the relay") } catch URLError.timedOut {}
        let id = try await requester.exchange.sendText("After approval", to: issuer.id, expectedPolicy: .initial)
        if dropRetry {
            await inbox.fail("beforeStore")
            do { try await sync(requester); XCTFail("Lost confirmation retry") } catch URLError.timedOut {}
            let interrupted = try await requester.state()
            XCTAssertEqual(interrupted.friendOutbox.values.first?.requestID, add.requestID)
            XCTAssertEqual(interrupted.statuses[id]?.status, .queued)
        }

        try await sync(requester, vault: Vault(namespace: requester.namespace))
        let waiting = try await requester.state()
        XCTAssertTrue(waiting.friendOutbox.isEmpty)
        XCTAssertEqual(waiting.statuses[id]?.status, .queued)
        try await sync(issuer)
        let linked = try await issuer.state()
        XCTAssertEqual(linked.contacts[requester.id]?.connectedByLink, true)
        XCTAssertTrue(linked.history.isEmpty)

        try await sync(requester, date: Date() + 3)
        try await sync(issuer)
        let delivered = try await issuer.state()
        XCTAssertEqual(delivered.history.values.map(\.content), [.text("After approval")])
    }

    private func approve(_ issuer: GroupPhone, _ requester: GroupPhone) async throws {
        let add = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        let state = try await issuer.state()
        let review = try XCTUnwrap(state.pendingFriendRequests?[add.requestID]?.reviewID)
        try await pairing(issuer).decide(review, approve: true)
        try await sync(issuer)
    }

    func testAcknowledgementPrecedesManualConfirmationInLastSlot() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await approve(issuer, requester)
        await inbox.limit(1)
        await inbox.fail("beforeStore")
        do { try await sync(requester); XCTFail("Expected lost upload") } catch URLError.timedOut {}
        let number = try await pairing(requester).fingerprint(for: issuer.card).number
        try await pairing(requester).verify(issuer.card, proof: .number(number))
        try await sync(requester)
        let waiting = try await requester.state()
        XCTAssertTrue(waiting.friendOutbox.isEmpty)
        XCTAssertEqual(waiting.contacts[issuer.id]?.outbox.first?.isConfirmation, true)
        try await sync(issuer)
        let connected = try await issuer.state()
        XCTAssertEqual(connected.contacts[requester.id]?.connectedByLink, true)
        XCTAssertEqual(connected.contacts[requester.id]?.comparedLocally, false)
    }

    func testPendingAcknowledgementBlocksGroupAdmissionsAndProofsForThatPeer() async throws {
        let mailbox = GroupMailbox()
        let (owner, issuer, requester, _) = try await mailbox.phones(namespaces)
        let id = try await owner.service.create(title: "Club", peers: [issuer.id, requester.id])
        try await requester.service.refresh()
        try await issuer.service.refresh()
        let add = try await request(issuer, requester)
        try await requester.sync()
        try await issuer.sync()
        let claimed = try await issuer.state()
        let review = try XCTUnwrap(claimed.pendingFriendRequests?[add.requestID]?.reviewID)
        try await pairing(issuer).decide(review, approve: true)
        try await issuer.sync()
        await mailbox.limitInbox(of: issuer.id)
        await mailbox.fail("beforeDirectStore")
        do { try await requester.sync(); XCTFail("Expected lost upload") } catch URLError.timedOut {}
        try await requester.verify(issuer, in: id)
        let pending = try await requester.state()
        let roster = try pending.audience(for: id)
        _ = try await requester.exchange.sendGroup(.text("Later"), expected: roster)
        await mailbox.fail("beforeDirectStore")
        do { try await requester.sync(); XCTFail("Expected lost retry") } catch URLError.timedOut {}
        let premature = await mailbox.admissions
        XCTAssertTrue(premature.isEmpty, "An upload could occupy the last inbox slot")
        try await requester.sync()
        try await issuer.sync()
        let connected = try await issuer.state()
        XCTAssertEqual(connected.contacts[requester.id]?.connectedByLink, true)
        try await requester.sync()
        try await issuer.sync()
        try await requester.sync(now: Date().addingTimeInterval(61))
        try await issuer.sync()
        let state = try await issuer.state()
        XCTAssertTrue(state.history.values.contains { $0.content == .text("Later") })
    }

    func testRejectedAcknowledgementLeavesTheirGroupsAlone() async throws {
        let mailbox = GroupMailbox()
        let (owner, issuer, requester, _) = try await mailbox.phones(namespaces)
        let shared = try await owner.service.create(title: "Verified", peers: [issuer.id, requester.id])
        let dependent = try await owner.service.create(title: "Other", peers: [issuer.id, requester.id])
        for phone in [issuer, requester] { try await phone.service.refresh() }
        try await issuer.verify(requester, in: shared)
        try await requester.verify(issuer, in: shared)
        for phone in [issuer, requester, issuer] { try await phone.sync() }
        let add = try await request(issuer, requester)
        try await requester.sync()
        try await issuer.sync()
        let state = try await issuer.state()
        let review = try XCTUnwrap(state.pendingFriendRequests?[add.requestID]?.reviewID)
        try await pairing(issuer).decide(review, approve: true)
        try await issuer.sync()
        await mailbox.fail("beforeDirectStore")
        do { try await requester.sync(); XCTFail("Expected lost upload") } catch URLError.timedOut {}
        let pending = try await requester.state()
        for id in [shared, dependent] {
            _ = try await requester.exchange.sendGroup(.text("Club"), expected: pending.audience(for: id))
        }
        await mailbox.fail("rejectDirect")
        try await requester.sync()
        try await requester.sync()
        try await issuer.sync()
        let failed = try await requester.state()
        XCTAssertFalse(failed.canMessage(issuer.id, in: .direct(issuer.id)))
        for id in [shared, dependent] { XCTAssertTrue(failed.canMessage(issuer.id, in: .group(id))) }
        XCTAssertEqual(failed.groups[shared]?.proofs, pending.groups[shared]?.proofs)
        let received = try await issuer.state()
        XCTAssertEqual(Set(received.history.values.map(\.peer)), [shared, dependent])
    }

    func testRejectedAcknowledgementKeepsIndependentMutualComparison() async throws {
        let (requester, issuer, _, _) = try await GroupMailbox().phones(namespaces)
        try await approve(issuer, requester)
        await inbox.fail("conflict")
        try await sync(requester)
        let state = try await requester.state()
        XCTAssertEqual(state.contacts[issuer.id]?.canSend, true)
        XCTAssertEqual(state.contacts[issuer.id]?.comparedLocally, true)
        XCTAssertEqual(state.contacts[issuer.id]?.connectedByLink, false)
    }

    func testRejectedAcknowledgementFailsQueuedChatAndFreshLinkRecovers() async throws {
        try await terminalAcknowledgement(expired: false)
    }

    func testUnsentExpiredAcknowledgementFailsQueuedChatAndFreshLinkRecovers() async throws {
        try await terminalAcknowledgement(expired: true)
    }

    private func terminalAcknowledgement(expired: Bool) async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await approve(issuer, requester)
        await inbox.fail("beforeStore")
        do { try await sync(requester); XCTFail("Expected lost upload") } catch URLError.timedOut {}
        let queued = try await requester.exchange.sendText("Do not release", to: issuer.id, expectedPolicy: .initial)
        let before = try await requester.state()
        let ack = try XCTUnwrap(before.friendOutbox.values.first)
        if !expired { await inbox.fail("conflict") }
        let later = Date(timeIntervalSince1970: Double(ack.expiresAt + 1) / 1000)
        try await sync(requester, vault: Vault(namespace: requester.namespace), date: expired ? later : Date())
        let failed = try await requester.state()
        XCTAssertTrue(failed.friendOutbox.isEmpty)
        XCTAssertEqual(failed.contacts[issuer.id]?.canSend, false)
        XCTAssertEqual(failed.statuses[queued]?.status, .failed)
        let attempts = try await inbox.uploads.map { try JSONDecoder().decode(Envelope.self, from: $0).deliveryID }
        XCTAssertFalse(attempts.contains(queued.relayID))
        try await sync(issuer, date: later)
        let issuerState = try await issuer.state()
        XCTAssertEqual(issuerState.contacts[requester.id]?.canSend, false)
        try await reconnect(issuer, requester)
        let after = try await requester.state()
        XCTAssertEqual(after.contacts[issuer.id]?.suspensionGeneration, before.contacts[issuer.id]?.suspensionGeneration)
        let recovered = try await issuer.state()
        XCTAssertTrue(recovered.history.isEmpty)
    }

    private func reconnect(_ issuer: GroupPhone, _ requester: GroupPhone) async throws {
        try await approve(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        for (phone, peer) in [(issuer, requester), (requester, issuer)] {
            let state = try await phone.state()
            XCTAssertEqual(state.contacts[peer.id]?.card, peer.card)
            XCTAssertEqual(state.contacts[peer.id]?.connectedByLink, true)
            XCTAssertEqual(state.contacts[peer.id]?.comparedLocally, false)
        }
    }

    func testUncollectedReceiptRecoversWithSamePinAndLaterFailurePreservesPriorTrust() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await approve(issuer, requester)
        try await sync(requester)
        let later = Date().addingTimeInterval(86_401)
        await inbox.expire(at: later)
        try await sync(issuer, date: later)
        let missed = try await issuer.state()
        XCTAssertEqual(missed.contacts[requester.id]?.canSend, false)
        let prior = try await requester.state()
        let pin = try XCTUnwrap(prior.contacts[issuer.id])
        XCTAssertTrue(pin.connectedByLink)
        try await reconnect(issuer, requester)
        try await approve(issuer, requester)
        await inbox.fail("conflict")
        try await sync(requester)
        let state = try await requester.state()
        XCTAssertEqual(state.contacts[issuer.id]?.suspensionGeneration, pin.suspensionGeneration)
        XCTAssertEqual(state.contacts[issuer.id]?.connectedByLink, true)
        _ = try await requester.exchange.sendText("Still connected", to: issuer.id, expectedPolicy: .initial)
        try await sync(requester)
        try await sync(issuer)
        let received = try await issuer.state()
        XCTAssertEqual(received.history.values.map(\.content), [.text("Still connected")])
    }

    func testSuspensionDuringFetchInvalidatesOriginalPinEvenAfterReview() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await issuer.vault.transaction { $0.observe(requester.card) }
        let add = try await request(issuer, requester)
        await inbox.add(envelope(add))
        try await sync(issuer) {
            try await issuer.vault.transaction { state in
                state.suspend(requester.id)
                state.contacts[requester.id]?.changed = false
            }
        }
        let fetched = await inbox.fetched, acks = await inbox.acknowledged
        XCTAssertEqual(fetched, [add.deliveryID.relayID])
        XCTAssertTrue(acks.isEmpty)
        let state = try await issuer.state()
        XCTAssertNil(state.pendingFriendRequests?[add.requestID])
        XCTAssertFalse(state.records.hasSession(with: requester.id))
    }

    func testARequestIsUnwantedOnceItsLinkIsCancelledDuringTheFetch() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        await inbox.add(envelope(add))
        let before = try await issuer.state()
        let id = try XCTUnwrap(before.friendInvites?.keys.first)
        let pairing = pairing(issuer), stamp = now
        try await sync(issuer) { try await pairing.cancelLink(id: id, now: stamp) }
        let state = try await issuer.state()
        XCTAssertTrue(state.friendInvites?.isEmpty == true)
        XCTAssertNil(state.contacts[requester.id])
        XCTAssertFalse(state.records.hasSession(with: requester.id))
        XCTAssertNil(state.pendingFriendRequests?[add.requestID])
        let acks = await inbox.acknowledged
        XCTAssertEqual(acks, [add.deliveryID.relayID])
    }

    func testChangedPrekeySuspendsAPendingRequestWithoutReplacingItsPin() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        let state = try await requester.state()
        let target = try SignalEngine(id: requester.id, records: state.records, pins: [:]).bootstrap()
        let replacement = SignalEngine(id: issuer.id, records: .init(), pins: [requester.id: requester.card.identityKey])
        _ = try replacement.bootstrap()
        try replacement.establish(target)
        let packet = try replacement.seal(Data([1]), to: requester.id)
        await inbox.add(Envelope(deliveryID: UUID().relayID, recipient: requester.id.relayID, expiresAt: add.expiresAt,
                                 kind: packet.kind, packet: packet.bytes, attachmentID: nil, ciphertext: nil,
                                 sender: issuer.id.relayID))
        try await sync(requester)
        let blocked = try await requester.state()
        XCTAssertEqual(blocked.contacts[issuer.id]?.card, issuer.card)
        XCTAssertEqual(blocked.contacts[issuer.id]?.changed, true)
        XCTAssertNil(blocked.pendingFriendRequests?[add.requestID])
        XCTAssertTrue(blocked.friendOutbox.isEmpty)
        XCTAssertFalse(blocked.records.hasSession(with: issuer.id))
        let uploads = await inbox.uploads
        XCTAssertTrue(uploads.isEmpty)
    }

    func testRejectedAndExpiredRequestsStopUploading() async throws {
        let (_, issuer, requester, other) = try await GroupMailbox().phones(namespaces)
        let rejected = try await request(issuer, requester)
        await inbox.fail("conflict")
        try await sync(requester)
        try await sync(requester)
        let afterRejection = try await requester.state()
        XCTAssertNil(afterRejection.pendingFriendRequests?[rejected.requestID])
        XCTAssertTrue(afterRejection.friendOutbox.isEmpty)
        let expired = try await request(issuer, other)
        try await sync(other, date: Date().addingTimeInterval(86_401))
        let afterExpiry = try await other.state()
        XCTAssertNil(afterExpiry.pendingFriendRequests?[expired.requestID])
        XCTAssertTrue(afterExpiry.friendOutbox.isEmpty)
        let uploads = await inbox.uploads
        XCTAssertEqual(uploads.count, 1)
    }

    func testRequestReceiptRequiresSuccessfulVaultWrite() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        await inbox.add(envelope(add))
        let fail = Mutex(false)
        let blocked = try Vault(namespace: issuer.namespace, beforeCommit: {
            if fail.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        do {
            try await sync(issuer, vault: blocked) { fail.withLock { $0 = true } }
            XCTFail("Uncommitted request")
        } catch CocoaError.fileWriteOutOfSpace {}
        let acks = await inbox.acknowledged
        XCTAssertTrue(acks.isEmpty)
        let state = try await issuer.state()
        XCTAssertNil(state.contacts[requester.id])
        XCTAssertFalse(state.records.hasSession(with: requester.id))
        try await sync(issuer)
        let committed = try await issuer.state()
        XCTAssertEqual(committed.pendingFriendRequests?[add.requestID]?.requester, requester.card)
    }

    func testDeclinePreservesGroupOnlyHistoryAndMessagingOnLegacyRelay() async throws {
        let (owner, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let id = try await owner.service.create(title: "Class", peers: [issuer.id, requester.id])
        try await issuer.service.refresh()
        try await requester.service.refresh()
        try await issuer.verify(requester, in: id)
        try await requester.verify(issuer, in: id)
        for phone in [issuer, requester, issuer] { try await phone.sync() }
        let before = try await requester.state()
        let roster = try before.audience(for: id)
        _ = try await requester.exchange.sendGroup(.text("Before"), expected: roster)
        try await requester.sync()
        try await issuer.sync()
        let add = try await request(issuer, requester)
        try await requester.sync()
        try await issuer.sync()
        let pending = try await issuer.state()
        let review = try XCTUnwrap(pending.pendingFriendRequests?[add.requestID]?.reviewID)
        try await pairing(issuer).decide(review, approve: false)
        try await issuer.sync()
        try await requester.sync()
        let declined = try await requester.state()
        XCTAssertNil(declined.pendingFriendRequests?[add.requestID])
        XCTAssertEqual(declined.groups[id]?.proofs, before.groups[id]?.proofs)
        XCTAssertFalse(declined.canMessage(issuer.id, in: .direct(issuer.id)))
        _ = try await requester.exchange.sendGroup(.text("After"), expected: roster)
        try await requester.sync()
        try await issuer.sync()
        let state = try await issuer.state()
        XCTAssertEqual(state.contacts[requester.id]?.isFriend, false)
        XCTAssertEqual(state.history.count, 2)
        XCTAssertTrue(state.history.values.allSatisfy { $0.conversation == .group(id) && state.canView($0) })
    }

    private func texts(_ state: LocalState) -> [String] {
        state.history.values.compactMap { if case .text(let text) = $0.content { text } else { nil } }.sorted()
    }

    func testOnlyWhatPeopleSendAsksForANotification() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        func alerts() async throws -> [Bool] {
            try await inbox.uploads.map {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
                XCTAssertNotEqual(body["alert"] as? Bool, false, "The relay takes true or nothing")
                return body["alert"] as? Bool == true
            }
        }
        // The request and its approval do. The confirmations after them don't.
        try await reconnect(issuer, requester)
        let connecting = try await alerts()
        XCTAssertGreaterThan(connecting.count, 2)
        XCTAssertEqual(connecting, [true, true] + Array(repeating: false, count: connecting.count - 2))

        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 1, height: 1))
        _ = try await requester.exchange.sendText("Hello", to: issuer.id, expectedPolicy: .initial)
        try await sync(requester)
        _ = try await requester.exchange.send(photo, to: issuer.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        try await sync(requester)
        _ = try await requester.exchange.setDuration(.oneDay, for: issuer.id)
        try await sync(requester)
        let sent = try await alerts().dropFirst(connecting.count)
        XCTAssertEqual(Array(sent), [true, true, false])
    }

    func testRemovedFriendIsDeletedAndHeardAgainOnlyAfterANewLink() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await reconnect(issuer, requester)
        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 1, height: 1))
        _ = try await requester.exchange.sendText("Hello", to: issuer.id, expectedPolicy: .initial)
        _ = try await requester.exchange.send(photo, to: issuer.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        try await sync(requester)
        try await sync(issuer)
        _ = try await issuer.exchange.send(photo, to: requester.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        let before = try await issuer.state()
        XCTAssertEqual(before.history.count, 3)
        XCTAssertEqual(before.attachmentIDs.count, 2)

        try await pairing(issuer).removeFriend(requester.card)
        var state = try await issuer.state()
        XCTAssertTrue(state.history.isEmpty && state.inbox.isEmpty && state.statuses.isEmpty && state.attachmentIDs.isEmpty)
        XCTAssertEqual(state.contacts[requester.id]?.card, requester.card)
        XCTAssertEqual(state.contacts[requester.id]?.isFriend, false)
        XCTAssertEqual(state.contacts[requester.id]?.outbox.isEmpty, true)
        XCTAssertNil(state.name(of: requester.id))
        XCTAssertTrue(Inbox(state).friends.allSatisfy { $0.id != requester.id })
        do { try await pairing(issuer).removeFriend(requester.card); XCTFail("Removed twice") } catch {}

        // They aren't told, and nothing they send now is kept or left to fill the inbox.
        let text = try await requester.exchange.sendText("Still there?", to: issuer.id, expectedPolicy: .initial)
        let media = try await requester.exchange.send(photo, to: issuer.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        try await sync(requester)
        try await sync(issuer)
        state = try await issuer.state()
        XCTAssertTrue(state.history.isEmpty && state.attachmentIDs.isEmpty)
        XCTAssertEqual(state.silenced, [requester.id: []])
        let sent = try await requester.state()
        XCTAssertEqual(sent.statuses[text]?.status, .sent)
        let finished = await inbox.acknowledged
        for id in [text, media] { XCTAssertTrue(finished.contains(id.relayID)) }

        // A new link connects them again, whoever offers it.
        for (offering, asking) in [(issuer, requester), (requester, issuer)] {
            if offering.id == requester.id { try await pairing(issuer).removeFriend(requester.card) }
            try await reconnect(offering, asking)
            _ = try await requester.exchange.sendText("Back", to: issuer.id, expectedPolicy: .initial)
            _ = try await issuer.exchange.sendText("Hi", to: requester.id, expectedPolicy: .initial)
            for phone in [requester, issuer, requester] { try await sync(phone) }
            state = try await issuer.state()
            XCTAssertEqual(texts(state), ["Back", "Hi"])
            XCTAssertEqual(state.removedFriends?.isEmpty, true)
        }
        let mutes = await inbox.mutes
        XCTAssertEqual(mutes, [[], nil], "The second time, this phone asked them itself")
    }

    func testWhatFollowsTheApprovalArrivesWithIt() async throws { try await writeBehindTheApproval(reversed: false) }

    func testWhatFollowsTheApprovalCanBeListedFirst() async throws { try await writeBehindTheApproval(reversed: true) }

    private func writeBehindTheApproval(reversed: Bool) async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let add = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        let review = try await issuer.state().pendingFriendRequests?[add.requestID]?.reviewID
        try await pairing(issuer).decide(XCTUnwrap(review), approve: true)
        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 1, height: 1))
        _ = try await issuer.exchange.sendText("Hi", to: requester.id, expectedPolicy: .initial)
        _ = try await issuer.exchange.send(photo, to: requester.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for _ in 0..<2 { try await sync(issuer) }
        let sent = try await issuer.state()
        XCTAssertEqual(sent.history.values.map(\.status), [.sent, .sent])
        XCTAssertEqual(sent.friendWaits?.count, 1, "Not confirmed yet")
        if reversed { await inbox.reverse() }
        for _ in 0..<2 { try await sync(requester) }
        let received = try await requester.state()
        XCTAssertEqual(received.contacts[issuer.id]?.canSend, true)
        XCTAssertEqual(texts(received), ["Hi"])
        XCTAssertEqual(received.history.count, 2)
        for phone in [issuer, requester] { try await sync(phone) }
        let confirmed = try await issuer.state()
        XCTAssertEqual(confirmed.friendWaits?.isEmpty, true)
    }

    /// They asked by a link, got no answer, and have a new link now.
    func testAFriendRequestClaimsANewBundleAfter30DaysWithoutAnAnswer() async throws {
        let mail = GroupMailbox(), (_, issuer, requester, other) = try await mail.phones(namespaces)
        for (phone, age, answered, claims) in [(requester, tooLongUnanswered, false, [false]),
                                               (other, 400 * 86_400, true, [])] as [(GroupPhone, TimeInterval, Bool, [Bool])] {
            _ = try await request(issuer, phone)
            // Nothing is left of that request but the contact and the session.
            _ = try await phone.vault.transaction { $0.sweepPhotos(at: Date() + 35 * 86_400) }
            let left = try await phone.state()
            XCTAssertTrue(left.friendOutbox.isEmpty && left.records.hasSession(with: issuer.id))
            try await phone.vault.startSession(with: issuer.vault, age, answered: answered)

            let before = await mail.bundles.claims.count
            _ = try await request(issuer, phone)
            let asked = try await mail.bundles.asked(since: before)
            XCTAssertEqual(asked, claims)
            try await sync(phone)
            try await sync(issuer)
            let requests = try await issuer.state().pendingFriendRequests?.values.map(\.requester.id) ?? []
            XCTAssertTrue(requests.contains(phone.id))
        }
    }

    /// The issuer asked them by a link over 30 days ago and heard nothing. Now they ask.
    func testAnAnswerClaimsANewBundleWhenTheOldSessionCanNoLongerSeal() async throws {
        let mail = GroupMailbox(), (_, issuer, first, second) = try await mail.phones(namespaces)
        for (requester, approve) in [(first, true), (second, false)] {
            try await issuer.vault.transaction { $0.observe(requester.card) }
            let add = try await request(issuer, requester)
            try await issuer.vault.receive(add, from: requester.vault)
            let before = try await issuer.state(), review = try XCTUnwrap(before.pendingFriendRequests?[add.requestID]?.reviewID)
            await mail.useUpKeys(of: requester.id)
            do {
                try await pairing(issuer).decide(review, approve: approve)
                XCTFail("They had no bundle")
            } catch Relay.Failure.status(409) {}
            let after = try await issuer.state()
            XCTAssertEqual(after.pendingFriendRequests, before.pendingFriendRequests, "It can still be decided")
            XCTAssertEqual(after.records, before.records)

            let bundle = try await requester.vault.transaction { state in
                let engine = SignalEngine(id: requester.id, records: state.records, pins: [:]), bundle = try engine.bootstrap()
                state.records = try engine.records()
                return bundle
            }
            await mail.replaceKeys(of: requester.id, with: [bundle])
            let claims = await mail.bundles.claims.count
            try await pairing(issuer).decide(review, approve: approve)
            let asked = try await mail.bundles.asked(since: claims)
            XCTAssertEqual(asked, [false])
            for phone in [issuer, requester, issuer] { try await sync(phone) }
            let (one, other) = (try await issuer.state(), try await requester.state())
            XCTAssertEqual(other.pendingFriendRequests?.isEmpty, true, "The answer arrived")
            XCTAssertEqual(other.contacts[issuer.id]?.canSend, approve)
            XCTAssertEqual(one.contacts[requester.id]?.canSend, approve)
            XCTAssertEqual(one.friendWaits?.isEmpty ?? true, true)
        }
    }

    /// Nothing comes of either, whatever bundle this phone gets.
    func testADecisionThatCannotBeMadeClaimsNoBundle() async throws {
        let mail = GroupMailbox(), (_, issuer, first, second) = try await mail.phones(namespaces)
        for (requester, isExpired) in [(first, true), (second, false)] {
            try await issuer.vault.transaction { $0.observe(requester.card) }
            let add = try await request(issuer, requester)
            try await issuer.vault.receive(add, from: requester.vault)
            let review = try await issuer.vault.transaction { state in
                let request = try XCTUnwrap(state.pendingFriendRequests?[add.requestID]), review = try XCTUnwrap(request.reviewID)
                if isExpired {
                    let invite = try XCTUnwrap(state.friendInvites?[review]), day: Int64 = 86_400_000
                    state.friendInvites?[review] = FriendInvite(
                        id: review, issuer: invite.issuer, challengeDigest: invite.challengeDigest,
                        issuedAt: invite.issuedAt - day, expiresAt: invite.expiresAt - day, label: nil)
                    state.pendingFriendRequests?[request.id] = PendingFriendRequest(
                        id: request.id, inviteID: review, issuer: request.issuer, requester: request.requester,
                        peerGeneration: request.peerGeneration, challengeDigest: request.challengeDigest,
                        issuedAt: request.issuedAt - day, expiresAt: request.expiresAt - day, name: request.name)
                } else {
                    state.contacts[requester.id] = Contact(card: requester.card)
                }
                return review
            }
            let before = await mail.bundles.claims.count, state = try await issuer.state()
            do {
                try await pairing(issuer).decide(review, approve: true)
                XCTFail("Decided")
            } catch Pairing.Failure.invalidInvite { XCTAssertTrue(isExpired) }
            catch Pairing.Failure.identityChanged { XCTAssertFalse(isExpired) }
            let asked = try await mail.bundles.asked(since: before), after = try await issuer.state()
            XCTAssertEqual(asked, [])
            XCTAssertEqual(after.pendingFriendRequests, state.pendingFriendRequests)
        }
    }

    /// While this phone can't read a session, no new one may take its place. A claim would only use up their bundle.
    func testNobodyIsAskedForABundleThatADamagedSessionWouldWaste() async throws {
        let mail = GroupMailbox(), (friend, issuer, requester, other) = try await mail.phones(namespaces)
        let number = try await pairing(friend).fingerprint(for: issuer.card).number
        try await friend.vault.startSession(with: issuer.vault, 3600)

        try await other.vault.transaction { $0.observe(issuer.card) }
        try await other.vault.startSession(with: issuer.vault, 3600)
        let url = try await pairing(issuer).issueLink(now: now), link = try await pairing(other).previewLink(url, now: now)

        try await issuer.vault.transaction { $0.observe(requester.card) }
        let add = try await request(issuer, requester)
        try await issuer.vault.receive(add, from: requester.vault)
        let waiting = try await issuer.state(), review = try XCTUnwrap(waiting.pendingFriendRequests?[add.requestID]?.reviewID)

        let actions: [(String, GroupPhone, (Pairing) async throws -> Void)] = [
            ("compare", friend, { try await $0.verify(issuer.card, proof: .number(number)) }),
            ("send the comparison again", friend, { try await $0.resend(issuer.card) }),
            ("ask", other, { try await $0.request(link, name: "Avery") }),
            ("approve", issuer, { try await $0.decide(review, approve: true) }),
            ("decline", issuer, { try await $0.decide(review, approve: false) }),
        ]
        for (name, phone, action) in actions {
            let intact = try await phone.state().records
            try await phone.vault.transaction { $0.records = try intact.damaged() }
            let before = await mail.bundles.claims.count, state = try await phone.state()
            do {
                try await action(pairing(phone))
                XCTFail(name)
            } catch let error { XCTAssertFalse(error is Pairing.Failure || error is Relay.Failure, "\(name): \(error)") }
            let asked = try await mail.bundles.asked(since: before), after = try await phone.state()
            XCTAssertEqual(asked, [], name)
            XCTAssertEqual(after.records, state.records, name)
            XCTAssertEqual(after.pendingFriendRequests, state.pendingFriendRequests, name)
            try await phone.vault.transaction { $0.records = intact }
        }
        // The number is still what counts first.
        let intact = try await friend.state().records
        try await friend.vault.transaction { $0.records = try intact.damaged() }
        do { try await pairing(friend).verify(issuer.card, proof: .number("1")); XCTFail("Wrong number") }
        catch Pairing.Failure.invalidProof {}
    }

    /// The request arrives through the bundle that others were given as well.
    func testAFriendRequestFallsBackToTheirLastResortBundle() async throws {
        let mail = GroupMailbox(), (_, issuer, first, second) = try await mail.phones(namespaces)
        func ask(_ requester: GroupPhone) async throws -> [Bool] {
            let before = await mail.bundles.claims.count
            var failure: Error?
            do { _ = try await request(issuer, requester) } catch { failure = error }
            let asked = try await mail.bundles.asked(since: before)
            if let failure {
                guard case Relay.Failure.status(409) = failure else { throw failure }
                let state = try await requester.state()
                XCTAssertTrue(state.friendOutbox.isEmpty && !state.records.hasSession(with: issuer.id))
            }
            return asked
        }
        await mail.useUpKeys(of: issuer.id)
        var asked = try await ask(first)
        XCTAssertEqual(asked, [false, true], "They have published none")
        try await pairing(issuer).publishKeys(clock: SyncTime(Date()))
        await mail.setOlder(true)
        asked = try await ask(first)
        XCTAssertEqual(asked, [false, true], "This relay knows none")
        await mail.setOlder(false)
        for (count, requester) in [first, second].enumerated() {
            asked = try await ask(requester)
            XCTAssertEqual(asked, [false, true])
            try await sync(requester)
            try await sync(issuer)
            let requests = try await issuer.state().pendingFriendRequests?.values.map(\.requester.id) ?? []
            XCTAssertEqual(Set(requests), Set([first, second].prefix(count + 1).map(\.id)))
        }
    }

    func testAFriendRequestTakesAnOrdinaryBundleWhileThereIsOne() async throws {
        let mail = GroupMailbox(), (_, issuer, first, second) = try await mail.phones(namespaces)
        try await pairing(issuer).publishKeys(clock: SyncTime(Date()))
        _ = try await request(issuer, first)
        await mail.setOlder(true)
        _ = try await request(issuer, second)
        let asked = try await mail.bundles.asked()
        XCTAssertEqual(asked, [false, false])
    }

    func testMessagesSentWhileANewRequestIsDecidedArriveOnceItIsApproved() async throws {
        let (_, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        try await reconnect(issuer, requester)
        try await pairing(issuer).removeFriend(requester.card)
        let add = try await request(issuer, requester)
        try await sync(requester)
        try await sync(issuer)
        _ = try await requester.exchange.sendText("Hello again", to: issuer.id, expectedPolicy: .initial)
        try await sync(requester)
        try await sync(issuer)
        let review = try await issuer.state().pendingFriendRequests?[add.requestID]?.reviewID
        try await pairing(issuer).decide(XCTUnwrap(review), approve: true)
        let approved = try await PushNames().naming(Inbox(issuer.state()))
        XCTAssertNotNil(approved.friends[requester.id], "They can write before this phone hears back")
        let asking = try await PushNames().naming(Inbox(requester.state()))
        XCTAssertEqual(asking.asked?.count, 0, "They still hold the friendship")
        for phone in [issuer, requester, issuer, issuer] { try await sync(phone) }
        let state = try await issuer.state()
        let names = PushNames().naming(Inbox(state))
        XCTAssertNotNil(names.friends[requester.id])
        XCTAssertEqual(state.history.values.map(\.content), [.text("Hello again")])
    }

    func testSharedGroupsGoOnAfterAFriendIsRemoved() async throws {
        let (owner, issuer, requester, _) = try await GroupMailbox().phones(namespaces)
        let id = try await owner.service.create(title: "Club", peers: [issuer.id, requester.id])
        for phone in [issuer, requester] { try await phone.service.refresh() }
        try await issuer.verify(requester, in: id)
        try await requester.verify(issuer, in: id)
        for phone in [issuer, requester, issuer] { try await phone.sync() }
        try await owner.vault.transaction { $0.friendNames = [issuer.id: "Avery"] }
        try await Pairing(vault: owner.vault, relay: owner.relay).removeFriend(issuer.card)
        var state = try await owner.state()
        XCTAssertFalse(state.canMessage(issuer.id, in: .direct(issuer.id)))
        XCTAssertTrue(state.canMessage(issuer.id, in: .group(id)))
        XCTAssertFalse(try XCTUnwrap(state.contacts[issuer.id]).trusted(in: UUID()), "Only groups they already shared")
        XCTAssertEqual(state.friendNames?[issuer.id], "Avery", "Its members still need names")

        _ = try await owner.exchange.sendGroup(.text("From the owner"), expected: state.audience(for: id))
        let member = try await issuer.state()
        _ = try await issuer.exchange.sendGroup(.text("From a member"), expected: member.audience(for: id))
        let direct = try await issuer.exchange.sendText("Direct", to: owner.id, expectedPolicy: .initial)
        for phone in [owner, issuer, owner] { try? await phone.sync() }
        state = try await owner.state()
        XCTAssertEqual(texts(state), ["From a member", "From the owner"])
        XCTAssertTrue(state.history.values.allSatisfy { $0.conversation == .group(id) && state.canView($0) })
        XCTAssertNotNil(state.receipts[.delivery(sender: issuer.id, id: direct)])
        let received = try await issuer.state()
        XCTAssertTrue(received.history.values.contains { $0.content == .text("From the owner") })

        // Adding them back in person can stop before the comparison. The group goes on, also after another removal.
        XCTAssertEqual(state.silencedPeople, [issuer.id: [id]])
        try await Pairing(vault: owner.vault, relay: owner.relay).addFriend(issuer.card, name: "Avery")
        state = try await owner.state()
        XCTAssertEqual(state.contacts[issuer.id]?.canSend, false)
        XCTAssertTrue(state.canMessage(issuer.id, in: .group(id)))
        XCTAssertEqual(state.silencedPeople, [:])
        try await Pairing(vault: owner.vault, relay: owner.relay).removeFriend(issuer.card)
        state = try await owner.state()
        XCTAssertTrue(state.canMessage(issuer.id, in: .group(id)))

        // Its creator can still change the group.
        let details = try state.roster(for: id)
        try await owner.service.remove(requester.id, from: details)
        let changed = try await owner.state()
        XCTAssertEqual(changed.groups[id]?.roster.members.map(\.id).contains(issuer.id), true)
    }

    func testAGroupMadeByARemovedFriendIsFetchedLessAndLess() async throws {
        let (owner, member, other, _) = try await GroupMailbox().phones(namespaces)
        try await Pairing(vault: member.vault, relay: member.relay).removeFriend(owner.card)
        let id = try await owner.service.create(title: "Again", peers: [member.id, other.id])
        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 1, height: 1))
        _ = try await owner.exchange.sendGroup(.photo(photo, seconds: nil, retention: .saved),
                                               expected: owner.state().audience(for: id))
        try await owner.sync()
        var waits: [Int64] = []
        var date = Date()
        for _ in 0..<4 {
            try? await member.sync(now: date)
            let state = try await member.state()
            XCTAssertTrue(state.history.isEmpty && state.groups.isEmpty)
            XCTAssertEqual(state.silencedPeople, [owner.id: []])
            let rejection = try XCTUnwrap(state.videoRejections.values.first)
            waits.append(rejection.retry.after - Int64(date.timeIntervalSince1970 * 1000))
            date.addTimeInterval(301)
        }
        for (wait, expected) in zip(waits, [60_000, 120_000, 240_000, 300_000] as [Int64]) {
            XCTAssertEqual(Double(wait), Double(expected), accuracy: 10_000)
        }
    }
}
