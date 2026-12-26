import SignalKit
import SwiftUI
import UIKit
import XCTest
@testable import Mirage

/// Receipts for messages, and replies.
@MainActor
final class MarksTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    private var clock: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    // MARK: Setup

    private func phones() async throws -> [GroupPhone] {
        let (a, b, c, d) = try await mail.groups.phones(namespaces)
        return try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
    }

    private func club(_ all: [GroupPhone]) async throws -> GroupAudience {
        let (a, b, c) = (all[0], all[1], all[2])
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        for phone in [b, c, b, a] { try await phone.sync() }
        return try await a.state().audience(for: id)
    }

    private func photo() throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
    }

    private func text(_ body: String, from sender: GroupPhone, to recipient: GroupPhone,
                      reply: ItemReference? = nil) async throws -> ItemReference {
        let message = try await sender.exchange.sendText(body, to: recipient.id, reply: reply, expectedPolicy: .initial)
        try await sender.sync()
        return ItemReference(author: sender.id, message: message)
    }

    private func item(_ phone: GroupPhone, _ reference: ItemReference) async throws -> ChatItem {
        let state = try await phone.state()
        return try XCTUnwrap(state.history.values.first { $0.reference == reference })
    }

    private func stage(_ phone: GroupPhone, _ reference: ItemReference) async throws -> ChatItem.Stage? {
        try await item(phone, reference).stage
    }

    /// It appears on this phone's screen.
    private func see(_ reference: ItemReference, on phone: GroupPhone, at date: Date = Date()) async throws {
        let id = try await item(phone, reference).id
        try await phone.vault.transaction { state in
            state.markSeen(id, at: date)
            state.noteSnapDisplayed(id, at: date)
        }
    }

    private func marks(_ marks: [ItemMark], from sender: UUID, to recipient: UUID, group: UUID? = nil) -> ChatEvent {
        let now = clock
        return ChatEvent(deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds, sender: sender,
                         recipient: recipient, groupID: group, kind: .marks(marks))
    }

    private func read(_ event: ChatEvent, on phone: GroupPhone, ready: Set<UUID> = []) async throws {
        let now = clock
        try await phone.vault.transaction { state in
            _ = try state.acceptEvent(event, from: event.sender, delivery: event.deliveryID, expiry: event.expiresAt,
                                      now: now, ready: ready)
        }
    }

    private func waiting(_ phone: GroupPhone) async throws -> [PendingMarks] {
        try await phone.state().pendingMarks.map { Array($0.values) } ?? []
    }

    // MARK: Direct chats

    func testATextIsDeliveredThenRead() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let start = clock
        let hello = try await text("Hello", from: a, to: b)
        var shown = try await stage(a, hello)
        XCTAssertEqual(shown, .sent)
        for phone in [b, a] { try await phone.sync() }
        shown = try await stage(a, hello)
        XCTAssertEqual(shown, .delivered)
        try await see(hello, on: b)
        for phone in [b, a] { try await phone.sync() }
        let sent = try await item(a, hello)
        XCTAssertEqual(sent.stage, .read)
        let times = try XCTUnwrap(sent.marks?[b.id])
        XCTAssertTrue((start...clock).contains(try XCTUnwrap(times.delivered)))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(times.seen), try XCTUnwrap(times.delivered))
        XCTAssertEqual(sent.readers.map(\.id), [b.id])
        XCTAssertTrue(sent.receivers.isEmpty)

        let received = try await item(b, hello), left = try await waiting(b)
        XCTAssertNil(received.marks)
        XCTAssertTrue(received.readers.isEmpty && received.stage == nil)
        XCTAssertTrue(left.isEmpty)
        let receipts = await mail.sends(to: a.id)
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.allSatisfy { $0.alert == nil }, "A receipt never notifies")
        try await b.sync()
        let after = await mail.sends(to: a.id)
        XCTAssertEqual(after.count, 2)
    }

    func testMarksForOnePersonShareAPacket() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        var texts: [ItemReference] = []
        for body in ["One", "Two", "Three"] { texts.append(try await text(body, from: a, to: b)) }
        try await b.sync()
        var sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        for reference in texts { try await see(reference, on: b) }
        try await b.sync()
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
        try await a.sync()
        for reference in texts {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .read)
        }
    }

    func testALongCatchUpTakesSeveralPacketsInOneSync() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b)
        try await b.sync()
        let now = clock
        try await b.vault.transaction { state in
            var pending = PendingMarks(peer: a.id, generation: try XCTUnwrap(state.contacts[a.id]).suspensionGeneration,
                                       thread: .direct(a.id))
            for _ in 0..<PendingMarks.limit {
                pending.add(ItemMark(item: ItemReference(author: a.id, message: UUID()), stage: .seen, at: now))
            }
            pending.add(ItemMark(item: hello, stage: .seen, at: now))
            state.pendingMarks = [PendingMarks.key(a.id, in: .direct(a.id)): pending]
        }
        let before = await mail.sends(to: a.id).count
        try await b.sync()
        let left = try await waiting(b), after = await mail.sends(to: a.id).count
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(after - before, 2)
        try await a.sync()
        let shown = try await stage(a, hello)
        XCTAssertEqual(shown, .read)
    }

    func testAPhotoSavedInChatReportsBothTimes() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let message = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        let picture = ItemReference(author: a.id, message: message)
        for phone in [a, b, a] { try await phone.sync() }
        var shown = try await stage(a, picture)
        XCTAssertEqual(shown, .delivered)
        let opened = Date()
        try await see(picture, on: b, at: opened)
        for phone in [b, a] { try await phone.sync() }
        shown = try await stage(a, picture)
        XCTAssertEqual(shown, .read)
        let sent = try await item(a, picture)
        XCTAssertEqual(sent.readers.first?.at, Int64(opened.timeIntervalSince1970 * 1000))
        XCTAssertEqual(sent.openedBy, [b.id])
    }

    // MARK: Groups

    func testEveryoneLearnsWhoOpenedASnapButOnlyTheAuthorWhoReadTheRest() async throws {
        let all = try await phones(), a = all[0], b = all[1], c = all[2]
        let roster = try await club(all)
        var sent: [ItemReference] = []
        for content in [GroupContent.photo(try photo(), seconds: 5, retention: .replay),
                        .photo(try photo(), seconds: nil, retention: .saved), .text("Hello")] {
            sent.append(ItemReference(author: a.id, message: try await a.exchange.sendGroup(content, expected: roster)))
        }
        for phone in [a, b, c, a] { try await phone.sync() }
        for reference in sent {
            let shown = try await item(a, reference)
            XCTAssertEqual(shown.stage, .delivered)
            XCTAssertEqual(Set(shown.receivers.map(\.id)), [b.id, c.id])
            try await see(reference, on: b)
        }
        for phone in [b, a, c] { try await phone.sync() }
        for (index, reference) in sent.enumerated() {
            let author = try await item(a, reference), other = try await item(c, reference)
            XCTAssertEqual(author.stage, .read)
            XCTAssertEqual(author.readers.map(\.id), [b.id])
            XCTAssertEqual(author.receivers.map(\.id), [c.id])
            XCTAssertEqual(other.readers.map(\.id), index == 0 ? [b.id] : [], "Only a snap's openers are for everyone")
            XCTAssertNil(other.stage)
            if index > 0 { XCTAssertNil(other.marks) }
        }
        let opener = try await item(b, sent[0])
        XCTAssertTrue(opener.readers.isEmpty)
    }

    // MARK: What is refused

    func testOnlyAMemberOfTheConversationCanMarkAndOnlyWithinReason() async throws {
        let all = try await phones(), a = all[0], b = all[1], c = all[2]
        let roster = try await club(all), group = roster.id
        let hello = try await text("Hello", from: a, to: b)
        let club = ItemReference(author: a.id, message: try await a.exchange.sendGroup(.text("Club"), expected: roster))
        for phone in [a, b, c] { try await phone.sync() }
        func mark(_ reference: ItemReference, at time: Int64? = nil) -> ItemMark {
            ItemMark(item: reference, stage: .seen, at: time ?? clock)
        }
        // From someone outside the chat, under the wrong chat, and about something that doesn't exist.
        try await read(marks([mark(hello)], from: c.id, to: a.id), on: a)
        try await read(marks([mark(hello)], from: b.id, to: a.id, group: group), on: a, ready: [group])
        try await read(marks([mark(ItemReference(author: a.id, message: UUID()))], from: b.id, to: a.id), on: a)
        // About somebody else's text, which is for its author alone.
        try await read(marks([mark(club)], from: b.id, to: c.id, group: group), on: c, ready: [group])
        let direct = try await item(a, hello), other = try await item(c, club), held = try await a.state().heldMarks
        XCTAssertNil(direct.marks?[c.id])
        XCTAssertNotEqual(direct.stage, .read)
        XCTAssertNil(other.marks)
        XCTAssertNil(held)

        // A wrong clock can't put it before the sending or in the future. The first time stays.
        try await read(marks([mark(hello, at: .max)], from: b.id, to: a.id), on: a)
        var seen = try await item(a, hello).marks?[b.id]?.seen
        XCTAssertLessThanOrEqual(try XCTUnwrap(seen), clock)
        try await read(marks([mark(hello, at: 0)], from: b.id, to: a.id), on: a)
        try await read(marks([mark(hello)], from: b.id, to: a.id), on: a)
        seen = try await item(a, hello).marks?[b.id]?.seen
        XCTAssertEqual(seen, direct.issuedAt)

        try await read(marks(Array(repeating: mark(ItemReference(author: c.id, message: UUID())), count: 61),
                             from: b.id, to: a.id), on: a)
        let flooded = try await a.state().heldMarks
        XCTAssertNil(flooded)
    }

    func testHeldMarksAreLimitedForEachPerson() async throws {
        let all = try await phones(), a = all[0], b = all[1], c = all[2]
        let roster = try await club(all), group = roster.id
        func flood(from peer: UUID) async throws {
            let unknown = (0..<PendingMarks.limit).map { _ in
                ItemMark(item: ItemReference(author: peer == b.id ? c.id : b.id, message: UUID()), stage: .seen, at: clock)
            }
            try await read(marks(unknown, from: peer, to: a.id, group: group), on: a, ready: [])
        }
        try await flood(from: c.id)
        for _ in 0..<5 { try await flood(from: b.id) }
        let held = try await a.state().heldMarks ?? []
        XCTAssertEqual(held.count { $0.peer == b.id }, HeldMark.limit)
        XCTAssertEqual(held.count { $0.peer == c.id }, PendingMarks.limit)
        try await a.sync()
        var left = try await a.state().heldMarks
        XCTAssertEqual(left?.count, held.count, "Someone's copy can still be on its way")
        try await a.sync(now: Date() + Double(Snap.lifetimeMilliseconds) / 1000 + 60)
        left = try await a.state().heldMarks
        XCTAssertTrue(left?.isEmpty != false)
    }

    func testAnOpeningIsKeptUntilTheSnapArrives() async throws {
        let all = try await phones(), a = all[0], b = all[1], c = all[2]
        let roster = try await club(all), group = roster.id
        let snap = ItemReference(author: a.id, message: UUID())
        try await read(marks([ItemMark(item: snap, stage: .seen, at: clock)], from: c.id, to: b.id, group: group),
                       on: b, ready: [group])
        // Nothing of it waits at the relay yet.
        for _ in 0..<2 { try await b.sync() }
        let held = try await b.state().heldMarks
        XCTAssertEqual(held?.map(\.mark.item), [snap])

        let now = clock
        try await b.vault.transaction { state in
            let context = GroupMessageContext(groupID: group, revision: roster.revision, messageID: snap.message,
                                              sender: roster.member(a.id)!, owner: roster.member(b.id)!)
            state.recordGroup(.photo(retention: .replay, seconds: nil), context: context, id: UUID(), issuedAt: now - 1_000,
                              policy: nil)
        }
        try await b.sync()
        let shown = try await item(b, snap), left = try await b.state().heldMarks
        XCTAssertEqual(shown.readers.map(\.id), [c.id])
        XCTAssertNil(left)
    }

    func testAPhotoThatCannotBeSentIsNotLeftBehind() async throws {
        let all = try await phones(), b = all[1], tunnel = Tunnel()
        let a = GroupPhone(namespace: all[0].namespace, card: all[0].card, vault: all[0].vault,
                           relay: try Relay(base: all[0].relay.base) { [mail] request in
                               try await tunnel.check(request)
                               return try await mail.respond(request)
                           })
        for phone in [a, b] { try await phone.sync() }
        _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .replay)
        // Every receipt from the friend begins another turn, and Signal remembers five.
        for index in 1...8 {
            _ = try await a.exchange.sendText("\(index)", to: b.id, expectedPolicy: .initial)
            do { try await a.sync(); XCTFail("No room for a photo") } catch URLError.timedOut {}
            try await b.sync()
        }
        var arrived = try await b.state().history.values.filter { !$0.outgoing }
        XCTAssertEqual(arrived.count, Contact.overtakingLimit)
        await tunnel.leave()
        for phone in [a, b] { try await phone.sync() }
        arrived = try await b.state().history.values.filter { !$0.outgoing }
        XCTAssertEqual(arrived.count, 9)
        XCTAssertEqual(arrived.count { $0.isSnap }, 1)
        let sender = try await a.state().contacts[b.id]
        XCTAssertEqual(sender?.outbox.count, 0)
        XCTAssertNil(sender?.overtaken)
    }

    /// Lets only small things through.
    private actor Tunnel {
        private var inside = true
        func leave() { inside = false }
        func check(_ request: URLRequest) throws {
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            if inside, body?["ciphertext"] is String { throw URLError(.timedOut) }
        }
    }

    // MARK: Delivery problems

    func testNothingGoesToBuild6UntilItIsUpdated() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        await mail.downgrade(a.id)
        let hello = try await text("Hello", from: a, to: b)
        try await see(hello, after: b)
        try await b.sync()
        var sent = await mail.sends(to: a.id)
        XCTAssertTrue(sent.isEmpty)
        await mail.upgrade(a.id)
        try await b.vault.transaction { $0.build7Peers = [a.id] }
        try await b.sync()
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await a.sync()
        let shown = try await stage(a, hello)
        XCTAssertEqual(shown, .read)
    }

    private func see(_ reference: ItemReference, after phone: GroupPhone) async throws {
        try await phone.sync()
        try await see(reference, on: phone)
    }

    func testRefusedMarksWaitAndGoWithLaterOnes() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let first = try await text("One", from: a, to: b), start = Date()
        await mail.refuse(a.id)
        try await b.sync(now: start)
        var left = try await waiting(b)
        XCTAssertEqual(left.first?.waiting.count, 1)
        XCTAssertNil(left.first?.sending)
        let second = try await text("Two", from: a, to: b)
        try await b.sync(now: start + 5)
        var sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1, "The refusal is respected")
        try await b.sync(now: start + 600)
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
        left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
        try await a.sync(now: start + 600)
        for reference in [first, second] {
            let shown = try await stage(a, reference)
            XCTAssertEqual(shown, .delivered)
        }
    }

    /// The clock was ten hours ahead when the relay had no room, and the wait ends by that clock.
    func testMarksRefusedByAWrongClockGoOutOnceItIsRight() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b), start = Date()
        await mail.setClock(start)
        await mail.refuse(a.id)
        try await b.sync(now: start + 36_000)
        var sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await b.sync(now: start)
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2, "Tried at once")
        try await a.sync()
        let shown = try await stage(a, hello)
        XCTAssertEqual(shown, .delivered)
    }

    /// Then its answer was lost. A sealed packet is sent again as it is, but the relay can't have taken this one.
    func testMarksSealedByAWrongClockAreSealedAgain() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b), start = Date(), ahead = start + 36_000
        await mail.setClock(start)
        await mail.refuse(a.id)
        try await b.sync(now: ahead)
        await mail.interceptSend { throw URLError(.timedOut) }
        try await b.sync(now: ahead + 90)
        let left = try await waiting(b)
        XCTAssertNotNil(left.first?.sending)
        for _ in 1...2 { try await b.sync(now: start) }
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 3, "Refused, lost and taken")
        try await a.sync()
        let shown = try await stage(a, hello)
        XCTAssertEqual(shown, .delivered)
    }

    func testALostReplyRepeatsTheSamePacket() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b)
        await mail.fail("reply")
        // Nobody has to know that a receipt failed.
        try await b.sync()
        try await see(hello, on: b)
        try await b.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.first?.packet, sent.dropFirst().first?.packet)
        try await b.sync()
        try await a.sync()
        let shown = try await stage(a, hello)
        XCTAssertEqual(shown, .read)
    }

    func testAMarkCanArriveBeforeTheSenderKnowsTheMessageWasTaken() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let message = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        let hello = ItemReference(author: a.id, message: message)
        await mail.fail("reply")
        do { try await a.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        try await see(hello, after: b)
        try await b.sync()
        await mail.fail("reply")
        do { try await a.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        let early = try await item(a, hello), held = try await a.state().heldMarks
        XCTAssertEqual(early.stage, .sending)
        XCTAssertNil(early.marks)
        XCTAssertEqual(held?.count, 2)
        try await a.sync()
        let shown = try await stage(a, hello), left = try await a.state().heldMarks
        XCTAssertEqual(shown, .read)
        XCTAssertNil(left)
    }

    func testMarksEndAfterAWeekWithARemovedFriendAndWithTheAccount() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        _ = try await text("Hello", from: a, to: b)
        await mail.refuse(a.id)
        try await b.sync()
        let state = try await b.state()
        XCTAssertEqual(state.pendingMarks?.count, 1)
        var later = state
        later.pruneMarks(now: clock + PendingMarks.lifetime - 60_000)
        XCTAssertEqual(later.pendingMarks?.count, 1)
        later.pruneMarks(now: clock + PendingMarks.lifetime)
        XCTAssertEqual(later.pendingMarks?.isEmpty, true)

        var changed = state
        changed.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
        changed.pruneMarks(now: clock)
        XCTAssertEqual(changed.pendingMarks?.isEmpty, true)

        var removed = state
        removed.heldMarks = [HeldMark(peer: a.id, generation: UUID(), thread: .direct(a.id),
                                      mark: ItemMark(item: ItemReference(author: a.id, message: UUID()), stage: .seen, at: 0),
                                      until: .max)]
        try removed.removeFriend(a.card, now: clock)
        XCTAssertEqual(removed.pendingMarks?.isEmpty, true)
        XCTAssertEqual(removed.heldMarks?.isEmpty, true)

        var replaced = state
        replaced.account = nil
        XCTAssertNil(replaced.pendingMarks)
    }

    // MARK: Replies

    func testAReplyNamesTheSameItemOnBothPhonesAndCopiesNothing() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b)
        try await b.sync()
        let answer = try await text("Hi", from: b, to: a, reply: hello)
        try await a.sync()
        for phone in [a, b] {
            let reply = try await item(phone, answer)
            XCTAssertEqual(reply.reply, hello)
            XCTAssertEqual(reply.content, .text("Hi"))
            let original = try await item(phone, hello)
            XCTAssertNil(original.reply)
            let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(reply), encoding: .utf8))
            XCTAssertFalse(encoded.contains("Hello"))
        }
    }

    func testAGroupReplyReachesEveryMember() async throws {
        let all = try await phones()
        let roster = try await club(all)
        let first = ItemReference(author: all[0].id,
                                  message: try await all[0].exchange.sendGroup(.text("Lunch?"), expected: roster))
        for phone in all.prefix(3) { try await phone.sync() }
        let answer = ItemReference(author: all[1].id,
                                   message: try await all[1].exchange.sendGroup(.text("Yes", reply: first), expected: roster))
        for phone in [all[1], all[0], all[2]] { try await phone.sync() }
        for phone in all.prefix(3) {
            let shown = try await item(phone, answer)
            XCTAssertEqual(shown.reply, first)
        }
    }

    func testAReplyIsKeptWithTheDraftAndSentWithIt() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b)
        try await b.sync()
        let session = Session(vault: b.vault, relay: b.relay, camera: Camera())
        session.path = [.conversation(a.id)]
        session.active = true
        await session.refresh()
        let thread = ConversationID.direct(a.id), original = try await item(b, hello)
        session.setReply(original, in: thread)
        XCTAssertEqual(session.reply(in: thread)?.id, original.id)
        XCTAssertNil(session.reply(in: .direct(UUID())))
        // Clearing the text keeps the reply, and dropping the reply keeps the text.
        session.message(for: a.id).wrappedValue = "Hi"
        session.message(for: a.id).wrappedValue = ""
        XCTAssertNotNil(session.reply(in: thread))
        session.message(for: a.id).wrappedValue = "Hi"
        session.setReply(nil, in: thread)
        XCTAssertNil(session.reply(in: thread))
        XCTAssertEqual(session.message(for: a.id).wrappedValue, "Hi")
        session.setReply(original, in: thread)
        await session.sendMessage(to: a.id, expectedPolicy: session.policy(for: a.id))
        XCTAssertNil(session.alert)
        XCTAssertNil(session.reply(in: thread))
        XCTAssertEqual(session.message(for: a.id).wrappedValue, "")
        let sent = try await b.state().history.values.first { $0.outgoing }
        XCTAssertEqual(sent?.reply, hello)
        XCTAssertEqual(sent?.content, .text("Hi"))
    }

    func testAReplyEndsWithItsOriginal() async throws {
        let all = try await phones(), a = all[0], b = all[1]
        let hello = try await text("Hello", from: a, to: b)
        _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .replay)
        for phone in [a, b] { try await phone.sync() }
        let session = Session(vault: b.vault, relay: b.relay, camera: Camera())
        session.path = [.conversation(a.id)]
        session.active = true
        await session.refresh()
        let thread = ConversationID.direct(a.id), original = try await item(b, hello)
        let snap = try await b.state().history.values.first { $0.isSnap }
        XCTAssertFalse(session.setReply(try XCTUnwrap(snap), in: thread), "It isn't open yet")
        XCTAssertNil(session.messageDraft)
        for body in ["", "Hi"] {
            XCTAssertTrue(session.setReply(original, in: thread))
            session.message(for: a.id).wrappedValue = body
            try await b.vault.transaction { $0.history[original.id] = nil }
            await session.refresh()
            XCTAssertNil(session.messageDraft?.reply)
            XCTAssertEqual(session.messageDraft?.text, body.isEmpty ? nil : body)
            try await b.vault.transaction { $0.history[original.id] = original }
            await session.refresh()
        }
    }

    // MARK: What the chat shows

    func testOnlyAClearSidewaysDragActs() {
        let own = MessageDrag(replies: true, details: true), theirs = MessageDrag(replies: true, details: false)
        XCTAssertEqual(own.action(for: 58), .reply)
        XCTAssertEqual(own.action(for: -58), .details)
        XCTAssertNil(own.action(for: 57))
        XCTAssertNil(own.action(for: -57))
        XCTAssertNil(theirs.action(for: -200))
        XCTAssertEqual(theirs.offset(for: -200), 0)
        XCTAssertEqual(own.offset(for: 30), 30)
        XCTAssertEqual(own.offset(for: -30), -30)
        XCTAssertTrue((58..<84.01).contains(own.offset(for: 1_000)))
        XCTAssertGreaterThan(own.offset(for: 90), own.offset(for: 70))

        XCTAssertTrue(own.begins(velocity: CGPoint(x: 200, y: 50), x: 120))
        XCTAssertTrue(own.begins(velocity: CGPoint(x: -200, y: 50), x: 120))
        XCTAssertFalse(theirs.begins(velocity: CGPoint(x: -200, y: 50), x: 120))
        XCTAssertFalse(own.begins(velocity: CGPoint(x: 100, y: 100), x: 120), "Scrolling")
        XCTAssertFalse(own.begins(velocity: CGPoint(x: 400, y: 0), x: 10), "The system's way back")
        XCTAssertFalse(MessageDrag(replies: false, details: false).begins(velocity: CGPoint(x: 400, y: 0), x: 120))
    }

    func testTimesReadNaturally() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 15)))
        XCTAssertEqual(MessageTime.short(now - 59, now: now), "Now")
        XCTAssertEqual(MessageTime.short(now + 30, now: now), "Now")
        XCTAssertEqual(MessageTime.short(now - 6 * 60, now: now), "6m")
        XCTAssertEqual(MessageTime.short(now - 3_600, now: now), (now - 3_600).formatted(date: .omitted, time: .shortened))
        XCTAssertTrue(MessageTime.full(now - 3_600, now: now, calendar: calendar).hasPrefix("Today "))
        XCTAssertTrue(MessageTime.full(now - 86_400, now: now, calendar: calendar).hasPrefix("Yesterday "))
        XCTAssertFalse(MessageTime.full(now - 3 * 86_400, now: now, calendar: calendar).contains("day "))
        XCTAssertEqual(MessageTime.left(until: now + 30, now: now), "Less than a minute")
        XCTAssertEqual(MessageTime.left(until: now - 30, now: now), "Less than a minute")
        XCTAssertEqual(TimerMark.left(start: now, end: now + 100, now: now + 25), 0.75)
        XCTAssertEqual(TimerMark.left(start: now, end: now, now: now), 0)
        XCTAssertEqual(TimerMark.left(start: now, end: now + 100, now: now + 500), 0)
    }

    func testRightToLeftTextKeepsItsLastLine() {
        XCTAssertTrue(BubbleMarks.shareLine(with: "Hello 👋 café 你好"))
        XCTAssertFalse(BubbleMarks.shareLine(with: "שלום"))
        XCTAssertFalse(BubbleMarks.shareLine(with: "OK مرحبا"))
    }

    func testDetailsPlaceEveryoneOnce() {
        let people = (0..<5).map { _ in UUID() }
        var item = ChatItem(id: UUID(), peer: people[0], issuedAt: 0, content: .text("Hello"), policy: .initial,
                            temporaryExpiry: nil, status: .sent, directAuthor: UUID())
        XCTAssertEqual(MessageDetails.people(item) { _ in "River" }.sent.map(\.id), [people[0]])
        item.marks = [people[0]: ItemTimes(delivered: 1_000)]
        XCTAssertEqual(MessageDetails.people(item) { _ in "River" }.delivered.map(\.id), [people[0]])
        item.marks?[people[0]]?.seen = 2_000
        let shown = MessageDetails.people(item) { _ in "River" }
        XCTAssertEqual(shown.read.map(\.at), [Date(timeIntervalSince1970: 2)])
        XCTAssertTrue(shown.delivered.isEmpty && shown.sent.isEmpty && shown.waiting.isEmpty && shown.failed.isEmpty)
        // Opened, as told by a build before times were kept.
        item.marks = nil
        item.openedBy = [people[0]]
        XCTAssertEqual(MessageDetails.people(item) { _ in "River" }.read, [.init(id: people[0], name: "River", at: nil)])
        XCTAssertEqual(item.stage, .read)
    }
}
