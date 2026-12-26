import Foundation
import SignalKit
import Synchronization
import UIKit
import XCTest
@testable import Mirage

/// The shared group mailbox, plus app versions, inbox order and failures.
actor ReactionRelay {
    typealias Object = [String: Any]

    let groups = GroupMailbox()
    private(set) var requests: [Data] = []
    private(set) var sends: [Envelope] = []
    private(set) var acks: [String] = []
    private var arrivals: [String] = []
    private var older = Set<String>()
    private var newestFirst = false
    private var unavailable = Set<String>()
    private var faults = Set<String>()
    private var refused = Set<String>()
    private var onSend: (@Sendable () async throws -> Void)?
    /// Weak, because XCTest keeps every test until the run ends, and with it this relay.
    private var vaults: [String: () -> Vault?] = [:]
    private var clock: Date?

    /// From now on, refuse what lasts longer than a day by this clock, or has expired, as the real relay does.
    func setClock(_ date: Date) { clock = date }

    private func refuses(_ expiry: Int64) -> Bool {
        guard let clock else { return false }
        let now = Int64(clock.timeIntervalSince1970 * 1000)
        return expiry <= now || expiry > now + 86_400_000 + 300_000
    }

    /// Leave receipts out of the counts, and spare them the faults meant for something else.
    /// A real relay can't tell them apart, so this asks the phone that sends one.
    func ignoreReceipts(of phones: [GroupPhone]) {
        for phone in phones { vaults[phone.id.relayID] = { [weak vault = phone.vault] in vault } }
    }

    private func isReceipt(_ request: URLRequest, _ id: String?) async throws -> Bool {
        guard let vault = vaults[request.value(forHTTPHeaderField: "X-Mirage-Device") ?? ""]?() else { return false }
        return try await vault.inspect { state, _ in
            state.pendingMarks?.values.contains { $0.sending?.id.relayID == id } == true
        }
    }

    /// The next send to this person finds their inbox or this sender's quota full.
    func refuse(_ peer: UUID) { refused.insert(peer.relayID) }
    /// This account last opened Mirage on Build 6.
    func downgrade(_ peer: UUID) { older.insert(peer.relayID) }
    func upgrade(_ peer: UUID) { older.remove(peer.relayID) }
    func listNewestFirst() { newestFirst = true }
    func hold(_ delivery: UUID) { unavailable.insert(delivery.relayID) }
    func release() { unavailable = [] }
    func forgetAcks() { acks = [] }
    func fail(_ fault: String) { faults.insert(fault) }
    func interceptSend(_ action: @escaping @Sendable () async throws -> Void) { onSend = action }
    func sends(to peer: UUID) -> [Envelope] { sends.filter { $0.recipient == peer.relayID } }

    func respond(_ request: URLRequest) async throws -> (Int, Data) {
        let bytes = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
        let id = body["deliveryID"] as? String
        requests.append(bytes)
        switch request.url?.lastPathComponent {
        case "video-capability":
            let ids = try XCTUnwrap(body["ids"] as? [String])
            return (200, try JSONSerialization.data(withJSONObject: ["supported": ids.filter { !older.contains($0) }]))
        case "send" where try await isReceipt(request, id):
            arrivals.append(try XCTUnwrap(id))
        case "send":
            sends.append(try JSONDecoder().decode(Envelope.self, from: bytes))
            let action = onSend
            onSend = nil
            try await action?()
            if faults.remove("reject") != nil { return (409, Data()) }
            if let recipient = body["recipient"] as? String, refused.remove(recipient) != nil { return (429, Data()) }
            // The real relay also looks for room before it looks at the expiry.
            if let sent = sends.last, refuses(sent.expiresAt) { return (409, Data()) }
            arrivals.append(try XCTUnwrap(id))
            let reply = try await groups.respond(request)
            if faults.remove("reply") != nil { throw URLError(.timedOut) }
            return reply
        case "group-send":
            arrivals.append(try XCTUnwrap((body["delivery"] as? Object)?["deliveryID"] as? String))
        case "list":
            if body["cursor"] != nil { throw URLError(.timedOut) }
            let (status, data) = try await groups.respond(request)
            var page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
            var entries = try XCTUnwrap(page["entries"] as? [Object]).sorted {
                (arrivals.lastIndex(of: $0["deliveryID"] as! String) ?? 0)
                    < (arrivals.lastIndex(of: $1["deliveryID"] as! String) ?? 0)
            }
            if newestFirst { entries.reverse() }
            if faults.remove("nextPage") != nil {
                entries = Array(entries.prefix(1))
                page["cursor"] = 1
            }
            page["entries"] = entries
            return (status, try JSONSerialization.data(withJSONObject: page))
        case "fetch":
            if let id, unavailable.contains(id) { return (503, Data()) }
        case "ack":
            acks.append(try XCTUnwrap(id))
        default: break
        }
        return try await groups.respond(request)
    }
}

/// One inbox for clips, direct messages and group messages, counting each delivery's trips.
actor ClipRelay {
    typealias Object = [String: Any]

    let clips = VideoMailbox()
    private(set) var sends: [Envelope] = []
    private(set) var fetches: [String] = []
    private(set) var acks: [String] = []
    private(set) var withheld: [String] = []
    private var grouped = Set<String>()
    private var hidden = Set<String>()
    private var delayed: String?

    /// Leave the next message to this person out of the listing until it's released.
    func withholdNext(for peer: UUID) { delayed = peer.relayID }
    func release() { hidden = [] }

    func respond(_ request: URLRequest) async throws -> (Int, Data) {
        guard let route = request.url?.lastPathComponent, ["send", "group-send", "list", "fetch", "ack"].contains(route)
        else { return try await clips.respond(request) }
        let bytes = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
        let delivery = body["delivery"] as? Object ?? body
        let id = delivery["deliveryID"] as? String
        if route.hasSuffix("send"), let id, let peer = delayed, delivery["recipient"] as? String == peer {
            delayed = nil
            withheld.append(id)
            hidden.insert(id)
        }
        switch route {
        case "send": sends.append(try JSONDecoder().decode(Envelope.self, from: bytes))
        case "group-send": grouped.insert(try XCTUnwrap(id))
        case "fetch": fetches.append(try XCTUnwrap(id))
        case "ack": acks.append(try XCTUnwrap(id))
        default:
            var entries: [Object] = []
            for (_, data) in try await [clips.respond(request), clips.groups.respond(request)] {
                let page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
                entries += try XCTUnwrap(page["entries"] as? [Object])
            }
            entries.removeAll { hidden.contains($0["deliveryID"] as? String ?? "") }
            return (200, try JSONSerialization.data(withJSONObject: ["entries": entries]))
        }
        if let id, grouped.contains(id) { return try await clips.groups.respond(request) }
        return try await clips.respond(request)
    }
}

@MainActor
final class ReactionTests: XCTestCase {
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
        await mail.ignoreReceipts(of: [a, b, c, d])
        return try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
    }

    /// An open store takes about five files, and a process in the simulator can have 2,560. A long run came to that.
    func testTheRelayKeepsNoStoreOpen() async throws {
        weak var vault: Vault?
        do { vault = try await phones().first?.vault }
        for _ in 0..<100 where vault != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(vault)
    }

    /// A and B both hold the text "Hello" from A, and know each other's version.
    private func friends() async throws -> (GroupPhone, GroupPhone, ItemReference) {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let message = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        for phone in [a, b, a] { try await phone.sync() }
        return (a, b, ItemReference(author: a.id, message: message))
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

    @discardableResult
    private func post(_ text: String, from phone: GroupPhone, to roster: GroupAudience) async throws -> ItemReference {
        let message = try await phone.exchange.sendGroup(.text(text), expected: roster)
        try await phone.sync()
        return ItemReference(author: phone.id, message: message)
    }

    private func item(_ phone: GroupPhone, _ reference: ItemReference) async throws -> ChatItem {
        let state = try await phone.state()
        return try XCTUnwrap(state.history.values.first { $0.reference == reference })
    }

    private func reactions(_ phone: GroupPhone, _ reference: ItemReference) async throws -> [UUID: Reaction]? {
        try await item(phone, reference).reactions
    }

    private func react(_ phone: GroupPhone, _ emoji: String?, to reference: ItemReference) async throws {
        let id = try await item(phone, reference).id, now = clock
        try await phone.vault.transaction { try $0.react(emoji, to: id, now: now) }
    }

    /// Seal and send an event directly, as a modified client could.
    @discardableResult
    private func deliver(_ kind: ChatEvent.Kind, from sender: GroupPhone, to recipient: GroupPhone,
                         group: UUID? = nil) async throws -> UUID {
        let now = clock
        let event = ChatEvent(deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                              sender: sender.id, recipient: recipient.id, groupID: group, kind: kind)
        try await deliver(event.encode(), id: event.deliveryID, expires: event.expiresAt, from: sender, to: recipient)
        return event.deliveryID
    }

    private func deliver(_ payload: Data, id: UUID, expires: Int64, from sender: GroupPhone,
                         to recipient: GroupPhone) async throws {
        let (account, envelope) = try await sender.vault.transaction { state in
            let engine = SignalEngine(id: sender.id, records: state.records,
                                      pins: [recipient.id: recipient.card.identityKey])
            let packet = try ControlPacket(engine.seal(payload, to: recipient.id))
            state.records = try engine.records()
            return (try state.enrolled(), packet.delivery(to: recipient.id, id: id, expiresAt: expires))
        }
        _ = try await sender.relay.authenticated(account).post(.send, envelope, as: Empty.self)
    }

    private func reaction(_ reaction: Reaction, to reference: ItemReference, from sender: UUID, to recipient: UUID,
                          group: UUID? = nil, issued: Int64? = nil) -> ChatEvent {
        let issued = issued ?? clock
        return ChatEvent(deliveryID: UUID(), issuedAt: issued, expiresAt: issued + Snap.lifetimeMilliseconds,
                         sender: sender, recipient: recipient, groupID: group, kind: .reaction(reference, reaction))
    }

    /// Read an authentic event. Its delivery is finished with, whatever happens to its reaction.
    private func read(_ event: ChatEvent, in state: inout LocalState, ready: Set<UUID> = []) throws {
        XCTAssertTrue(try state.acceptEvent(event, from: event.sender, delivery: event.deliveryID,
                                            expiry: event.expiresAt, now: clock, ready: ready))
    }

    private func lastSend(to phone: GroupPhone) async throws -> Envelope {
        let sent = await mail.sends(to: phone.id)
        return try XCTUnwrap(sent.last)
    }

    private func photo() throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
    }

    // MARK: Identity

    func testBothPhonesNameTheSameItem() async throws {
        let (a, b, hello) = try await friends()
        let reply = try await b.exchange.sendText("Reply", to: a.id, expectedPolicy: .initial)
        for retention in Retention.allCases {
            _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: retention, expectedPolicy: .initial)
        }
        for phone in [a, b, a] { try await phone.sync() }
        let left = try await a.state().history.values, right = try await b.state().history.values
        XCTAssertEqual(left.count, 4)
        XCTAssertEqual(right.count, 4)
        let sent = Dictionary(uniqueKeysWithValues: left.compactMap { item in item.reference.map { ($0, item) } })
        XCTAssertEqual(sent.count, 4)
        XCTAssertNotNil(sent[hello])
        XCTAssertNotNil(sent[ItemReference(author: b.id, message: reply)])
        for item in right {
            let other = try XCTUnwrap(sent[XCTUnwrap(item.reference)])
            XCTAssertEqual(item.content, other.content)
            XCTAssertEqual(item.issuedAt, other.issuedAt)
            XCTAssertEqual(item.reference?.author, item.author)
        }
    }

    func testEveryMemberNamesTheSameGroupText() async throws {
        let all = try await phones()
        let roster = try await club(all)
        let text = try await post("Hello, club", from: all[0], to: roster)
        for phone in all.prefix(3) {
            try await phone.sync()
            let copy = try await item(phone, text)
            XCTAssertEqual(copy.content, .text("Hello, club"))
            XCTAssertNil(copy.directMessage)
        }
    }

    func testBuild6ItemsStillLoadAndOnlyGroupOnesCanBeReactedTo() async throws {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let roster = try await club(all)
        try await post("Group", from: a, to: roster)
        _ = try await a.exchange.sendText("Direct", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        try await b.sync()

        let added: Set = ["directMessage", "directGeneration", "reactions", "pendingEvents"]
        func strip(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(strip) }
            guard let fields = value as? [String: Any] else { return value }
            return fields.filter { !added.contains($0.key) }.mapValues(strip)
        }
        let saved = try await PropertyListEncoder().encode(b.state())
        let fields = strip(try PropertyListSerialization.propertyList(from: saved, format: nil))
        let old = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        var state = try PropertyListDecoder().decode(LocalState.self, from: old)
        XCTAssertEqual(state.history.count, 2)
        XCTAssertNil(state.pendingEvents)
        let direct = try XCTUnwrap(state.history.values.first { $0.group == nil })
        let group = try XCTUnwrap(state.history.values.first { $0.group != nil })
        XCTAssertNil(direct.reference)
        XCTAssertFalse(state.canReact(to: direct))
        XCTAssertThrowsError(try state.react("👍", to: direct.id, now: clock))
        XCTAssertNotNil(group.reference)
        XCTAssertTrue(state.canReact(to: group))
        try state.react("👍", to: group.id, now: clock)
        XCTAssertEqual(state.history[group.id]?.reactions, [b.id: Reaction(emoji: "👍", revision: 1)])
        XCTAssertEqual(state.pendingEvents?.count, 2)
    }

    // MARK: Convergence

    func testReactingChangingAndRemovingConverge() async throws {
        let (a, b, hello) = try await friends()
        for (emoji, revision) in [("❤️", 1), ("😂", 2), (nil, 3), ("🔥", 4)] as [(String?, UInt64)] {
            try await react(b, emoji, to: hello)
            for phone in [b, a] { try await phone.sync() }
            for phone in [a, b] {
                let shown = try await reactions(phone, hello)
                XCTAssertEqual(shown, [b.id: Reaction(emoji: emoji, revision: revision)])
            }
            let pending = try await b.state().pendingEvents
            XCTAssertEqual(pending?.isEmpty, true)
        }
        // Your own items can be reacted to, and each person has one reaction.
        try await react(a, "👍", to: hello)
        for phone in [a, b] { try await phone.sync() }
        for phone in [a, b] {
            let shown = try await reactions(phone, hello)
            XCTAssertEqual(shown, [a.id: Reaction(emoji: "👍", revision: 1), b.id: Reaction(emoji: "🔥", revision: 4)])
        }
    }

    /// C hasn't written for 30 days since B first did, and has no keys on the relay at first.
    func testAReactionWaitsForTheNewSession() async throws {
        let all = try await phones(), (b, c) = (all[1], all[2])
        let hello = try await post("Hello", from: b, to: club(all))
        for phone in [c, b] { try await phone.sync() }
        try await b.vault.startSession(with: c.vault, tooLongUnanswered)
        try await react(b, "👍", to: hello)
        await mail.groups.fail("noKeys")
        for waits in [true, false] {
            let result = try await b.exchange.syncAll(now: Date())
            XCTAssertNil(result.failure)
            try await c.sync()
            let pending = try await b.state().pendingEvents?.values.map(\.peer), shown = try await reactions(c, hello)
            XCTAssertEqual(pending, waits ? [c.id] : [])
            XCTAssertEqual(shown, waits ? nil : [b.id: Reaction(emoji: "👍", revision: 1)])
        }
    }

    func testChoosingTheSameReactionAgainSendsNothing() async throws {
        let (_, b, hello) = try await friends()
        try await react(b, nil, to: hello)
        let untouched = try await b.state()
        XCTAssertNil(untouched.history.values.first?.reactions)
        XCTAssertNil(untouched.pendingEvents)
        try await react(b, "👍", to: hello)
        try await b.sync()
        try await react(b, "👍", to: hello)
        let again = try await b.state()
        XCTAssertEqual(again.pendingEvents?.isEmpty, true)
        XCTAssertEqual(again.history.values.first?.reactions, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    func testHighestRevisionWinsInAnyOrder() async throws {
        let (a, b, hello) = try await friends()
        for (emoji, revision) in [("😢", 3), ("❤️", 1), ("😂", 2), ("😮", 3)] as [(String, UInt64)] {
            try await deliver(.reaction(hello, Reaction(emoji: emoji, revision: revision)), from: b, to: a)
            try await a.sync()
            let shown = try await reactions(a, hello)
            XCTAssertEqual(shown, [b.id: Reaction(emoji: "😢", revision: 3)])
        }
        // A removal keeps its place, so an older choice arriving late can't return.
        let removal = [b.id: Reaction(emoji: nil, revision: 5)]
        try await deliver(.reaction(hello, Reaction(emoji: nil, revision: 5)), from: b, to: a)
        try await a.sync()
        var shown = try await reactions(a, hello)
        XCTAssertEqual(shown, removal)
        try await deliver(.reaction(hello, Reaction(emoji: "👍", revision: 4)), from: b, to: a)
        try await a.sync()
        shown = try await reactions(a, hello)
        XCTAssertEqual(shown, removal)
        let acks = await mail.acks
        let sends = await mail.sends(to: a.id)
        XCTAssertEqual(Set(sends.map(\.deliveryID)).subtracting(acks), [], "Older choices leave the relay too")
    }

    func testRedeliveryChangesNothing() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        try await b.sync()
        await mail.groups.fail("ack")
        do { try await a.sync(); XCTFail("Lost acknowledgement") } catch URLError.timedOut {}
        let first = try await a.state()
        XCTAssertEqual(first.history.values.first?.reactions, [b.id: Reaction(emoji: "👍", revision: 1)])
        try await a.sync()
        let second = try await a.state()
        XCTAssertEqual(second.history, first.history)
        XCTAssertEqual(second.receipts, first.receipts)
        let sent = await mail.sends(to: a.id)
        let acks = await mail.acks.filter { $0 == sent.last?.deliveryID }
        XCTAssertEqual(acks.count, 2)
    }

    // MARK: Sending

    func testTwoChangesBeforeASyncSendOnlyTheLast() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "❤️", to: hello)
        try await react(b, "🔥", to: hello)
        let queued = try await b.state()
        XCTAssertEqual(queued.pendingEvents?.count, 1)
        try await b.sync()
        try await a.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "🔥", revision: 2)])
    }

    func testChoiceMadeWhileAnOlderOneIsSendingStillGoesOut() async throws {
        for outcome in ["sent", "reply", "reject"] {
            let (a, b, hello) = try await friends()
            try await react(b, "❤️", to: hello)
            let id = try await item(b, hello).id, now = clock
            await mail.interceptSend { try await b.vault.transaction { try $0.react("😂", to: id, now: now) } }
            let before = await mail.sends(to: a.id).count
            if outcome != "sent" { await mail.fail(outcome) }
            do {
                try await b.sync()
                XCTAssertNotEqual(outcome, "reply")
            } catch URLError.timedOut { XCTAssertEqual(outcome, "reply") }
            let waiting = try await b.state().pendingEvents?.values.map { $0 } ?? []
            XCTAssertEqual(waiting.count, 1, outcome)
            XCTAssertEqual(waiting.first?.kind, .reaction(hello, Reaction(emoji: "😂", revision: 2)), outcome)
            XCTAssertNil(waiting.first?.packet, outcome)
            try await b.sync()
            try await a.sync()
            let sent = await mail.sends(to: a.id).dropFirst(before)
            XCTAssertEqual(sent.count, 2, outcome)
            XCTAssertEqual(Set(sent.map(\.deliveryID)).count, 2, outcome)
            let shown = try await reactions(a, hello)
            XCTAssertEqual(shown, [b.id: Reaction(emoji: "😂", revision: 2)], outcome)
            try await tearDown()
        }
    }

    func testLostReplyRetriesTheSamePacketWithoutHoldingBackOthers() async throws {
        let (a, b, hello) = try await friends()
        let second = ItemReference(author: a.id, message: try await a.exchange.sendText("Again", to: b.id,
                                                                                        expectedPolicy: .initial))
        for phone in [a, b] { try await phone.sync() }
        try await react(b, "👍", to: hello)
        try await react(b, "🔥", to: second)
        await mail.fail("reply")
        do { try await b.sync(); XCTFail("The lost reply should be reported") } catch URLError.timedOut {}
        let left = try await b.state().pendingEvents
        XCTAssertEqual(left?.count, 1)
        try await b.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 3)
        let retried = sent.filter { $0.deliveryID == left?.values.first?.deliveryID.relayID }
        XCTAssertEqual(retried.count, 2)
        XCTAssertEqual(Set(retried.map(\.packet)).count, 1)
        try await a.sync()
        for (reference, emoji) in [(hello, "👍"), (second, "🔥")] {
            let shown = try await reactions(a, reference)
            XCTAssertEqual(shown, [b.id: Reaction(emoji: emoji, revision: 1)])
        }
    }

    func testRejectedDeliveryIsNotRetried() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        await mail.fail("reject")
        try await b.sync()
        try await b.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        let pending = try await b.state().pendingEvents
        XCTAssertEqual(pending?.isEmpty, true)
    }

    func testUnsentReactionEndsAfterADay() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        let queued = try await b.state()
        let end = try XCTUnwrap(queued.pendingEvents?.values.first).expiresAt
        try await b.vault.transaction { state in
            let expiry = Date(timeIntervalSince1970: Double(end) / 1000)
            let next = try XCTUnwrap(state.sweepPhotos(at: expiry - 1))
            XCTAssertLessThanOrEqual(next, expiry)
            XCTAssertEqual(state.pendingEvents?.count, 1)
            _ = state.sweepPhotos(at: expiry)
            XCTAssertEqual(state.pendingEvents?.isEmpty, true)
        }
        try await b.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertTrue(sent.isEmpty)
    }

    func testReplacingTheAccountClearsPendingAndHeldEvents() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        var queued = try await b.state()
        try read(reaction(Reaction(emoji: "🔥", revision: 1), to: ItemReference(author: a.id, message: UUID()),
                          from: a.id, to: b.id), in: &queued)
        XCTAssertEqual(queued.pendingEvents?.count, 1)
        XCTAssertEqual(queued.heldEvents?.count, 1)
        var credential = queued
        credential.account = Account(card: b.card, credential: Data([9]), pending: [])
        XCTAssertNil(credential.pendingEvents)
        XCTAssertNil(credential.heldEvents)
        var identity = queued
        identity.account = Account(card: Card(id: UUID(), identityKey: Data()), credential: Data([1]), pending: [])
        XCTAssertNil(identity.pendingEvents)
        XCTAssertNil(identity.heldEvents)
        var replenished = queued
        replenished.account?.generation += 1
        XCTAssertEqual(replenished.pendingEvents?.count, 1)
        XCTAssertEqual(replenished.heldEvents?.count, 1)
    }

    // MARK: From a conversation

    func testReactingIsSavedAtOnceAndSentOnceAfterTheLastChange() async throws {
        let (a, b, hello) = try await friends()
        let session = Session(vault: b.vault, relay: b.relay, camera: Camera())
        session.active = true
        session.path = [.conversation(.direct(a.id))]
        await session.refresh()
        defer { session.leave() }
        let id = try await item(b, hello).id
        session.reactionDelay = .milliseconds(400)
        func queued() async throws -> [ChatEvent.Kind] { try await b.state().pendingEvents?.values.map(\.kind) ?? [] }
        for (revision, emoji) in ["❤️", nil, "🔥"].enumerated() {
            await session.react(emoji, to: id)
            // Closing the app now loses nothing.
            let waiting = try await queued()
            XCTAssertEqual(waiting, [.reaction(hello, Reaction(emoji: emoji, revision: UInt64(revision + 1)))])
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(session.thread(for: .direct(a.id)).first?.reaction(of: b.id), emoji)
        }
        var sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 0, "Each change starts the wait again")
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !queued().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await a.sync()
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "🔥", revision: 3)])

        // Leaving within the wait sends nothing yet. The next sync does.
        await session.react("👍", to: id)
        session.leave()
        try await Task.sleep(for: .milliseconds(600))
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await b.sync()
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
    }

    func testTheDefaultReactionIsAHeartUntilAnotherIsChosen() async throws {
        let (_, b, _) = try await friends()
        let session = Session(vault: b.vault, relay: b.relay, camera: Camera())
        session.active = true
        await session.refresh()
        XCTAssertEqual(session.inbox.defaultReaction, "❤️")
        await session.setDefaultReaction("🌘")
        for _ in 0..<500 where session.inbox.defaultReaction != "🌘" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.inbox.defaultReaction, "🌘")
        await session.setDefaultReaction("hello")
        XCTAssertEqual(session.inbox.defaultReaction, "🌘", "Only an emoji")
        XCTAssertNotNil(session.alert)
        let stored = try await b.state().defaultReaction
        XCTAssertEqual(stored, "🌘")
    }

    // MARK: Quota

    func testRefusedReactionWaitsWithoutHoldingBackOthers() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let first = try await post("One", from: a, to: roster), second = try await post("Two", from: a, to: roster)
        for phone in [b, c] { try await phone.sync() }
        let start = Date()
        try await react(b, "👍", to: first)
        await mail.refuse(c.id)
        try await b.sync(now: start)
        func attempts() async -> [Int] {
            let sends = await mail.sends
            return [a, c].map { phone in sends.count { $0.recipient == phone.id.relayID } }
        }
        var tries = await attempts()
        XCTAssertEqual(tries, [1, 1], "One refusal does not stop the other copy")

        // Other reactions go, even to the same person. The refused one waits quietly.
        try await react(b, "😮", to: second)
        try await b.sync(now: start + 1)
        tries = await attempts()
        XCTAssertEqual(tries, [2, 2])

        // Neither changing nor removing the choice skips the wait.
        try await react(b, nil, to: first)
        try await react(b, "🔥", to: first)
        try await b.sync(now: start + 55)
        tries = await attempts()
        XCTAssertEqual(tries, [3, 2])
        await mail.refuse(c.id)
        try await b.sync(now: start + 65)
        try await b.sync(now: start + 180)
        tries = await attempts()
        XCTAssertEqual(tries, [3, 3], "A second refusal waits longer")
        try await b.sync(now: start + 190)
        tries = await attempts()
        XCTAssertEqual(tries, [3, 4])
        let pending = try await b.state().pendingEvents
        XCTAssertEqual(pending?.isEmpty, true)
        let choices = [(first, Reaction(emoji: "🔥", revision: 3)), (second, Reaction(emoji: "😮", revision: 1))]
        for phone in [a, c] {
            try await phone.sync()
            for (reference, expected) in choices {
                let shown = try await reactions(phone, reference)
                XCTAssertEqual(shown, [b.id: expected])
            }
        }
    }

    func testChoiceMadeDuringARefusedSendStillWaits() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "❤️", to: hello)
        let id = try await item(b, hello).id, now = clock, start = Date()
        await mail.interceptSend { try await b.vault.transaction { try $0.react("😂", to: id, now: now) } }
        await mail.refuse(a.id)
        try await b.sync(now: start)
        try await b.sync(now: start + 1)
        var tries = await mail.sends(to: a.id).count
        XCTAssertEqual(tries, 1)
        try await b.sync(now: start + 65)
        tries = await mail.sends(to: a.id).count
        XCTAssertEqual(tries, 2)
        try await a.sync()
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "😂", revision: 2)])
    }

    /// The reaction's own wait ends first, but it goes out only after the message.
    func testAReactionBehindARefusedMessageAsksForNoSyncOfItsOwn() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        let start = Date()
        await mail.refuse(a.id)
        var resend = try await b.resend(now: start)
        assertClose(resend, 60)
        _ = try await b.exchange.sendText("Hi", to: a.id, expectedPolicy: .initial)
        for (seconds, wait) in [(1.0, 2), (10, 4), (20, 8), (30, 16), (50, 32)] {
            await mail.refuse(a.id)
            resend = try await b.resend(now: start + seconds)
            assertClose(resend, wait, "\(seconds)")
        }
        resend = try await b.resend(now: start + 65)
        assertClose(resend, 17)
        resend = try await b.resend(now: start + 100)
        XCTAssertNil(resend)
        try await a.sync()
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    private func talk(_ a: GroupPhone, _ b: GroupPhone, now: Date) async throws {
        for round in 1...10 {
            for (sender, recipient) in [(a, b), (b, a)] {
                _ = try await sender.exchange.sendText("\(round)", to: recipient.id, expectedPolicy: .initial)
                try await sender.sync(now: now)
                try await recipient.sync(now: now)
            }
        }
    }

    func testRefusedOpenReceiptIsStillReadableAfterAConversation() async throws {
        let (a, b, _) = try await friends()
        _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for phone in [a, b] { try await phone.sync() }
        try await b.vault.transaction { state in
            let id = try XCTUnwrap(state.inbox.first?.id)
            state.markSeen(id, at: Date())
            state.noteSnapDisplayed(id, at: Date())
            XCTAssertEqual(state.pendingOpens?.count, 1)
        }
        let start = Date()
        await mail.refuse(a.id)
        try await b.sync(now: start)
        let refused = try await lastSend(to: a)
        try await talk(a, b, now: start)
        await mail.refuse(a.id)
        try await b.sync(now: start + 65)
        try await b.sync(now: start + 180)
        var tries = await mail.sends(to: a.id)
        XCTAssertEqual(tries.count, 12, "A second refusal waits longer")
        try await b.sync(now: start + 190)
        tries = await mail.sends(to: a.id)
        XCTAssertEqual(tries.count, 13)
        XCTAssertEqual(tries.count { $0.deliveryID == refused.deliveryID || $0.packet == refused.packet }, 1)
        XCTAssertEqual(tries.last?.expiresAt, refused.expiresAt, "It says when the photo was opened")
        try await a.sync()
        let read = try await a.state(), done = try await b.state()
        XCTAssertEqual(read.history.values.compactMap(\.openedBy), [[b.id]])
        XCTAssertEqual(done.pendingOpens?.isEmpty, true)
    }

    /// The clock was ten hours ahead when the relay had no room, so the wait ends by that clock. So does
    /// the day to arrive, and the relay takes nothing that lasts longer than a day.
    func testAReactionQueuedByAWrongClockGoesOutOnceItIsRight() async throws {
        let (a, b, hello) = try await friends()
        let id = try await item(b, hello).id, start = Date(), ahead = start + 36_000
        await mail.setClock(start)
        try await b.vault.transaction { try $0.react("👍", to: id, now: Int64(ahead.timeIntervalSince1970 * 1000)) }
        await mail.refuse(a.id)
        try await b.sync(now: ahead)
        let before = await mail.sends(to: a.id).count
        try await b.sync(now: start)
        let tries = await mail.sends(to: a.id).count
        XCTAssertEqual(tries, before + 1, "Tried at once")
        let left = try await b.state().pendingEvents
        XCTAssertEqual(left?.isEmpty, true)
        try await a.sync()
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    func testAnOpenReceiptQueuedByAWrongClockGoesOutOnceItIsRight() async throws {
        let (a, b, _) = try await friends()
        _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for phone in [a, b] { try await phone.sync() }
        let start = Date(), ahead = start + 36_000
        await mail.setClock(start)
        try await b.vault.transaction { state in
            let id = try XCTUnwrap(state.inbox.first?.id)
            state.markSeen(id, at: ahead)
            state.noteSnapDisplayed(id, at: ahead)
            XCTAssertEqual(state.pendingOpens?.count, 1)
        }
        await mail.refuse(a.id)
        try await b.sync(now: ahead)
        let before = await mail.sends(to: a.id).count
        try await b.sync(now: start)
        let tries = await mail.sends(to: a.id).count
        XCTAssertEqual(tries, before + 1, "Tried at once")
        try await a.sync()
        let opened = try await a.state().history.values.compactMap(\.openedBy)
        XCTAssertEqual(opened, [[b.id]])
    }

    /// Under the wrong clock the relay had no room at first, and then its answer was lost. A sealed packet is
    /// sent again as it is, but the relay can't have taken this one.
    private func failTwice(_ phone: GroupPhone, to peer: GroupPhone, at date: Date) async throws {
        await mail.refuse(peer.id)
        try await phone.sync(now: date)
        await mail.interceptSend { throw URLError(.timedOut) }
        do { try await phone.sync(now: date + 90); XCTFail("Lost connection") } catch URLError.timedOut {}
    }

    func testAReactionSealedByAWrongClockIsSealedAgain() async throws {
        let (a, b, hello) = try await friends()
        let id = try await item(b, hello).id, start = Date(), ahead = start + 36_000
        await mail.setClock(start)
        try await b.vault.transaction { try $0.react("👍", to: id, now: Int64(ahead.timeIntervalSince1970 * 1000)) }
        try await failTwice(b, to: a, at: ahead)
        let packet = try await b.state().pendingEvents?.values.first?.packet
        XCTAssertNotNil(packet)
        let before = await mail.sends(to: a.id).count
        for _ in 1...2 { try await b.sync(now: start) }
        let tries = await mail.sends(to: a.id).count
        XCTAssertEqual(tries, before + 1)
        try await a.sync()
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    func testAnOpenReceiptSealedByAWrongClockIsSealedAgain() async throws {
        let (a, b, _) = try await friends()
        _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for phone in [a, b] { try await phone.sync() }
        let start = Date(), ahead = start + 36_000
        await mail.setClock(start)
        try await b.vault.transaction { state in
            let id = try XCTUnwrap(state.inbox.first?.id)
            state.markSeen(id, at: ahead)
            state.noteSnapDisplayed(id, at: ahead)
        }
        try await failTwice(b, to: a, at: ahead)
        let packet = try await b.state().pendingOpens?.values.first?.packet
        XCTAssertNotNil(packet)
        let before = await mail.sends(to: a.id).count
        for _ in 1...2 { try await b.sync(now: start) }
        let tries = await mail.sends(to: a.id).count
        XCTAssertEqual(tries, before + 1)
        try await a.sync()
        let opened = try await a.state().history.values.compactMap(\.openedBy)
        XCTAssertEqual(opened, [[b.id]])
    }

    func testARefusedOpenReceiptHoldsUpNoOther() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        for author in [b, c] { _ = try await a.exchange.sendText("Hello", to: author.id, expectedPolicy: .initial) }
        try await a.sync()
        for author in [b, c] {
            try await author.sync()
            _ = try await author.exchange.send(photo(), to: a.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
            try await author.sync()
        }
        try await a.sync()
        try await a.vault.transaction { state in
            for id in state.inbox.map(\.id) {
                state.markSeen(id, at: Date())
                state.noteSnapDisplayed(id, at: Date())
            }
            XCTAssertEqual(state.pendingOpens?.count, 2)
        }
        let start = Date()
        await mail.refuse(b.id)
        for (seconds, waiting, next) in [(0.0, 1, 60), (80, 0, nil)] as [(Double, Int, Int?)] {
            let resend = try await a.resend(now: start + seconds)
            assertClose(resend, next, "\(seconds)")
            let left = try await a.state().pendingOpens?.count
            XCTAssertEqual(left, waiting)
            for (author, told) in [(b, waiting == 0), (c, true)] {
                try await author.sync()
                let opened = try await author.state().history.values.compactMap(\.openedBy)
                XCTAssertEqual(opened, told ? [[a.id]] : [])
            }
        }
    }

    // A packet sealed before the wait would no longer open after this much conversation.
    func testRefusedReactionIsStillReadableAfterAConversation() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        let start = Date()
        await mail.refuse(a.id)
        try await b.sync(now: start)
        let refused = try await lastSend(to: a)
        try await talk(a, b, now: start)
        try await b.sync(now: start + 65)
        let sent = try await lastSend(to: a)
        XCTAssertNotEqual(sent.packet, refused.packet)
        XCTAssertNotEqual(sent.deliveryID, refused.deliveryID, "The relay may remember the first digest for this ID")
        XCTAssertEqual(sent.expiresAt, refused.expiresAt)
        try await a.sync()
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    func testTheRelayLearnsOfAReactionOnlyWhereItNotifies() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let group = try await post("Club", from: a, to: roster)
        let direct = ItemReference(author: a.id, message: try await a.exchange.sendText("Hi", to: b.id,
                                                                                        expectedPolicy: .initial))
        for phone in [a, b, c] { try await phone.sync() }
        let before = await mail.sends.count
        for reference in [group, direct] {
            try await react(b, "👨‍👩‍👧‍👦", to: reference)
            try await b.sync()
            try await react(b, "🇺🇸", to: reference)
            try await b.sync()
        }
        for phone in [a, c] { try await phone.sync() }
        let requests = await mail.requests
        for request in requests {
            let text = String(decoding: request, as: UTF8.self).lowercased()
            XCTAssertFalse(text.unicodeScalars.contains { $0.properties.isEmojiPresentation })
            for word in ["emoji", "\\ud83"] { XCTAssertFalse(text.contains(word), word) }
        }
        let sends = await mail.sends.dropFirst(before)
        XCTAssertEqual(sends.count, 6)
        XCTAssertTrue(sends.allSatisfy { $0.attachmentID == nil && $0.ciphertext == nil && $0.group == nil })
        // The author's asks for a notification and says that it is a reaction to something in the chat. The other
        // member's looks like a receipt. Neither names the item or the group.
        var found = 0
        for request in requests {
            guard let row = try JSONSerialization.jsonObject(with: request) as? [String: Any], row["packet"] != nil,
                  sends.contains(where: { $0.deliveryID == row["deliveryID"] as? String }) else {
                XCTAssertFalse(String(decoding: request, as: UTF8.self).contains("reaction"))
                continue
            }
            found += 1
            let told: Set = row["recipient"] as? String == a.id.relayID ? ["alert", "reaction"] : []
            XCTAssertEqual(Set(row.keys), told.union(["deliveryID", "recipient", "expiresAt", "kind", "packet"]))
            if !told.isEmpty { XCTAssertEqual(row["reaction"] as? String, "chat") }
            let text = String(decoding: request, as: UTF8.self).lowercased()
            for id in [group.message, direct.message, roster.id] { XCTAssertFalse(text.contains(id.relayID)) }
        }
        XCTAssertEqual(found, 6)
    }

    // MARK: Telling the author

    private func drain(_ phone: GroupPhone) async throws {
        for _ in 0..<12 {
            if try await !phone.exchange.sync(now: Date()) { return }
        }
        XCTFail("Still something to send")
    }

    /// Sends the events that wait on this phone. Returns what the relay got for each person.
    private func uploads(from phone: GroupPhone, sends: () async -> [Envelope]) async throws -> [UUID: Envelope] {
        let waiting = try await phone.state().pendingEvents ?? [:]
        try await drain(phone)
        let sent = await sends()
        return Dictionary(uniqueKeysWithValues: try waiting.values.map { event in
            (event.peer, try XCTUnwrap(sent.last { $0.deliveryID == event.deliveryID.relayID }))
        })
    }

    private func assertAsks(_ envelope: Envelope?, _ kind: String?, _ message: String = "", line: UInt = #line) {
        guard let envelope else { return XCTFail("Not sent. \(message)", line: line) }
        XCTAssertEqual(envelope.alert, kind == nil ? nil : true, message, line: line)
        XCTAssertEqual(envelope.reaction, kind, message, line: line)
    }

    func testAReactionAsksToNotifyTheAuthorAndSaysToWhat() async throws {
        let relay = ClipRelay(), (first, second, _, _) = try await relay.clips.groups.phones(namespaces)
        let phones = try [first, second].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { try await relay.respond($0) })
        }
        let (a, b) = (phones[0], phones[1])
        var kinds: [(message: UUID, kind: String, what: String)] = []
        kinds.append((try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial), "chat", "text"))
        for phone in [a, b, a] { try await drain(phone) }
        for (retention, kind) in [(Retention.replay, "snap"), (.saved, "chat")] {
            kinds.append((try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: retention, expectedPolicy: .initial),
                          kind, "\(retention) photo"))
            let clip = try VideoParts.seal(Data(repeating: 7, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
            kinds.append((try await a.exchange.sendVideo(
                clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true), to: .direct(b.id),
                playback: .loop, retention: retention, expectedPolicy: .initial, audience: nil), kind, "\(retention) video"))
        }
        for phone in [a, b, a] { try await drain(phone) }
        try await b.vault.transaction { state in
            XCTAssertEqual(state.history.count, 5)
            // A snap takes a reaction once it has been opened.
            for id in state.history.keys { state.markSeen(id, at: Date()) }
        }
        for (message, kind, what) in kinds {
            let reference = ItemReference(author: a.id, message: message)
            for (emoji, told) in [("🔥", kind), ("👍", kind), (nil, nil)] as [(String?, String?)] {
                try await react(b, emoji, to: reference)
                let sent = try await uploads(from: b) { await relay.sends }
                XCTAssertEqual(Array(sent.keys), [a.id])
                assertAsks(sent[a.id], told, "\(what), \(emoji ?? "taken back")")
            }
        }

        // Your own message is news to nobody.
        let own = ItemReference(author: b.id, message: try await b.exchange.sendText("Mine", to: a.id, expectedPolicy: .initial))
        for phone in [b, a, b] { try await drain(phone) }
        try await react(b, "👍", to: own)
        let quiet = try await uploads(from: b) { await relay.sends }
        assertAsks(quiet[a.id], nil, "own text")

        // Neither is a heart on a story.
        let picture = try VideoParts.seal(Data(repeating: 9, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
        let story = try await a.exchange.postStory(picture, content: StoryContent(media: .photo, preview: Data([1, 2, 3])))
        for phone in [a, b] { try await drain(phone) }
        let now = clock
        try await b.vault.transaction { XCTAssertTrue($0.setStoryHeart(true, on: story.reference, now: now)) }
        let heart = try await uploads(from: b) { await relay.sends }
        assertAsks(heart[a.id], nil, "heart")
    }

    func testInAGroupOnlyTheDeliveryToTheAuthorAsks() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let text = try await post("Club", from: a, to: club(all))
        for phone in [b, c] { try await phone.sync() }
        try await react(b, "👍", to: text)
        var sent = try await uploads(from: b) { await mail.sends }
        XCTAssertEqual(Set(sent.keys), [a.id, c.id])
        assertAsks(sent[a.id], "chat")
        assertAsks(sent[c.id], nil)
        try await react(b, nil, to: text)
        sent = try await uploads(from: b) { await mail.sends }
        for phone in [a, c] { assertAsks(sent[phone.id], nil, "taken back") }
        try await react(a, "🔥", to: text)
        sent = try await uploads(from: a) { await mail.sends }
        XCTAssertEqual(Set(sent.keys), [b.id, c.id])
        for phone in [b, c] { assertAsks(sent[phone.id], nil, "the author's own") }
    }

    /// The relay can't say which chat a reaction is in, so the phone that gets it keeps that.
    func testAPhoneKnowsWhereSomeoneLastReactedToWhatItSent() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let direct = ItemReference(author: a.id, message: try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial))
        let post = try await self.post("Club", from: a, to: roster)
        for phone in [b, c] { try await phone.sync() }
        let theirs = try await self.post("Mine", from: b, to: roster)
        for phone in [a, c] { try await phone.sync() }
        func chats(after emoji: String?, by phone: GroupPhone, on reference: ItemReference) async throws -> [UUID: String]? {
            try await react(phone, emoji, to: reference)
            for phone in [phone, a] { try await phone.sync() }
            return try await a.state().reactionChats
        }
        let one = "direct.\(b.id)", club = "group.\(roster.id)"
        var known = try await chats(after: "👍", by: a, on: post)
        XCTAssertNil(known, "Your own")
        known = try await chats(after: "👍", by: b, on: theirs)
        XCTAssertNil(known, "To something of theirs")
        known = try await chats(after: "👍", by: b, on: direct)
        XCTAssertEqual(known, [b.id: one])
        known = try await chats(after: "🔥", by: b, on: post)
        XCTAssertEqual(known, [b.id: club])
        known = try await chats(after: "🔥", by: c, on: post)
        XCTAssertEqual(known, [b.id: club, c.id: club])
        // Neither one taken back nor an older one that comes late has a notification.
        known = try await chats(after: nil, by: b, on: direct)
        XCTAssertEqual(known, [b.id: club, c.id: club])
        try await deliver(.reaction(direct, Reaction(emoji: "❤️", revision: 1)), from: b, to: a)
        try await a.sync()
        known = try await a.state().reactionChats
        XCTAssertEqual(known, [b.id: club, c.id: club])
        known = try await chats(after: "❤️", by: b, on: direct)
        XCTAssertEqual(known, [b.id: one, c.id: club])
        let others = try await [b.state().reactionChats, c.state().reactionChats]
        XCTAssertEqual(others, [nil, nil], "Nobody reacted to what they sent, except B")
    }

    func testWhereSomeoneReactedIsForgottenWithThatChat() async throws {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let roster = try await club(all), known = try await a.state(), now = clock
        let direct = ConversationID.direct(b.id).rowKey(), club = ConversationID.group(roster.id).rowKey()
        func left(of chat: String, after change: (inout LocalState) throws -> Void) rethrows -> [UUID: String]? {
            var state = known
            state.reactionChats = [b.id: chat]
            try change(&state)
            return state.reactionChats
        }
        XCTAssertEqual(try left(of: direct) { try $0.removeFriend(b.card, now: now) }, [:])
        XCTAssertEqual(try left(of: club) { try $0.removeFriend(b.card, now: now) }, [b.id: club], "Both are still in it")
        XCTAssertEqual(try left(of: club) { state in
            state.groups[roster.id]?.archive()
            try state.removeFriend(b.card, now: now)
        }, [:])
        XCTAssertNil(left(of: direct) { $0.account = Account(card: a.card, credential: Data([9]), pending: []) })
    }

    // MARK: Audience

    func testGroupReactionReachesOnlyMembersOnBuild7() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        await mail.downgrade(c.id)
        let roster = try await club(all)
        let text = try await post("Mixed", from: a, to: roster)
        for phone in [b, c] { try await phone.sync() }
        let before = await mail.sends(to: c.id).count
        try await react(b, "👍", to: text)
        for phone in [b, a, c] { try await phone.sync() }
        for phone in [a, b] {
            let shown = try await reactions(phone, text)
            XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
        }
        let skipped = try await reactions(c, text)
        XCTAssertNil(skipped)
        let after = await mail.sends(to: c.id).count
        XCTAssertEqual(after, before)
    }

    func testNobodyOnBuild7MeansNoReaction() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        await mail.downgrade(a.id)
        await mail.downgrade(c.id)
        let roster = try await club(all)
        let group = try await post("Old", from: a, to: roster)
        let direct = ItemReference(author: a.id, message: try await a.exchange.sendText("Hi", to: b.id,
                                                                                        expectedPolicy: .initial))
        for phone in [a, b] { try await phone.sync() }
        var state = try await b.state()
        for reference in [group, direct] {
            let item = try await item(b, reference)
            XCTAssertFalse(state.canReact(to: item))
            XCTAssertThrowsError(try state.react("👍", to: item.id, now: clock))
        }
        XCTAssertNil(state.pendingEvents)
        state.build7Peers = [c.id]
        let mixed = try await item(b, group), other = try await item(b, direct)
        XCTAssertTrue(state.canReact(to: mixed))
        XCTAssertFalse(state.canReact(to: other), "Someone else's version says nothing about this friend")
    }

    func testWhatCanBeReactedTo() async throws {
        let (a, b, hello) = try await friends()
        for retention in Retention.allCases {
            _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: retention, expectedPolicy: .initial)
        }
        _ = try await a.exchange.sendText("Waiting", to: b.id, expectedPolicy: .initial)
        _ = try await a.exchange.setDuration(.sevenDays, for: b.id)
        var state = try await a.state()
        for item in state.history.values {
            XCTAssertEqual(state.canReact(to: item), item.reference == hello, "Only an accepted item")
        }
        try await a.sync()
        state = try await a.state()
        XCTAssertEqual(state.history.count, 5)
        for item in state.history.values {
            XCTAssertEqual(state.canReact(to: item), item.content != .setting)
        }
        let queued = try XCTUnwrap(state.history.values.first { $0.content == .text("Waiting") })
        state.history[queued.id]?.status = .failed
        XCTAssertFalse(state.canReact(to: try XCTUnwrap(state.history[queued.id])))

        try await b.sync()
        let received = try await b.state()
        XCTAssertEqual(received.history.count, 5)
        for item in received.history.values {
            let expected: Bool = switch item.content {
            case .setting, .photo(retention: .replay, _): false
            default: true
            }
            XCTAssertEqual(received.canReact(to: item), expected, "\(item.content)")
        }
        let notice = try XCTUnwrap(received.history.values.first { $0.content == .setting })
        var copy = received
        XCTAssertThrowsError(try copy.react("👍", to: notice.id, now: clock))
        XCTAssertThrowsError(try copy.react("👍", to: UUID(), now: clock))
        let text = try XCTUnwrap(received.history.values.first { $0.reference == hello })
        XCTAssertThrowsError(try copy.react("hi", to: text.id, now: clock))
        XCTAssertNil(copy.pendingEvents)
    }

    func testOpenedSnapCanBeReactedToAndStaysSpent() async throws {
        let (a, b, _) = try await friends()
        _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .replay)
        for phone in [a, b] { try await phone.sync() }
        let received = try await b.state()
        let id = try XCTUnwrap(received.inbox.first).id
        let unopened = try XCTUnwrap(received.history[id])
        let reference = try XCTUnwrap(unopened.reference)
        do { try await react(b, "🔥", to: reference); XCTFail("It has not been opened") } catch {}
        let viewer = Viewer(vault: b.vault, wall: Date.init, monotonic: { .now })
        _ = try await viewer.open(id, now: Date())
        viewer.dismiss()
        let opened = try await item(b, reference)
        XCTAssertNotNil(opened.seenAt)
        try await react(b, "🔥", to: reference)
        for phone in [b, a, b] { try await phone.sync() }
        let after = try await b.state()
        var expected = opened
        expected.reactions = [b.id: Reaction(emoji: "🔥", revision: 1)]
        XCTAssertEqual(after.history[id], expected)
        XCTAssertTrue(after.inbox.isEmpty && after.attachmentIDs.isEmpty)
        do { _ = try await viewer.open(id, now: Date()); XCTFail("The view is spent") } catch {}
        let shown = try await reactions(a, reference)
        XCTAssertEqual(shown, expected.reactions)
    }

    func testReactionLeavesTimersUnreadCountsAndOrderAlone() async throws {
        let (a, b, hello) = try await friends()
        _ = try await a.exchange.sendText("Later", to: b.id, expectedPolicy: .initial)
        for phone in [a, b] { try await phone.sync() }
        let before = try await b.state()
        let unread = try XCTUnwrap(before.history.values.first { $0.reference == hello })
        XCTAssertNil(unread.seenAt)
        let activity = try XCTUnwrap(ChatActivity(Array(before.history.values)))
        XCTAssertEqual(activity.unread, 2)
        try await react(a, "👍", to: hello)
        for phone in [a, b] { try await phone.sync() }
        let after = try await b.state()
        var expected = unread
        expected.reactions = [a.id: Reaction(emoji: "👍", revision: 1)]
        XCTAssertEqual(after.history[unread.id], expected)
        XCTAssertNil(expected.deadline)
        XCTAssertEqual(after.history.count, 2)
        let next = try XCTUnwrap(ChatActivity(Array(after.history.values)))
        XCTAssertEqual(next.unread, activity.unread)
        XCTAssertEqual(next.sent, activity.sent)
        XCTAssertEqual(next.label, activity.label)

        // It ends with its item, sent or not.
        try await react(b, "🔥", to: hello)
        try await b.vault.transaction { state in
            state.markSeen(unread.id, at: Date())
            let end = try XCTUnwrap(state.history[unread.id]?.deadline)
            XCTAssertEqual(end, try XCTUnwrap(state.history[unread.id]?.seenAt) + 86_400)
            _ = state.sweepPhotos(at: end)
            XCTAssertNil(state.history[unread.id])
            XCTAssertEqual(state.pendingEvents?.isEmpty, true)
        }
    }

    func testDeletedItemDropsItsUnsentReaction() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        let id = try await item(b, hello).id
        try await b.vault.transaction { $0.history[id] = nil }
        try await b.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertTrue(sent.isEmpty)
        let pending = try await b.state().pendingEvents
        XCTAssertEqual(pending?.isEmpty, true)
    }

    func testPartlySentGroupItemCanBeReactedToAndFollowsEachCopy() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let message = try await a.exchange.sendGroup(.text("Slow"), expected: roster)
        let text = ItemReference(author: a.id, message: message)
        let waiting = try await item(a, text)
        let unsent = try await a.state()
        XCTAssertFalse(unsent.canReact(to: waiting))
        await mail.groups.fail("quota-" + c.id.relayID)
        try await a.sync()
        let partial = try await item(a, text)
        XCTAssertEqual(partial.status, .partial)
        let before = await mail.sends(to: c.id).count
        try await react(a, "👍", to: text)
        try await a.sync()
        var early = await mail.sends(to: c.id).count
        XCTAssertEqual(early, before, "C has no copy to react to yet")
        try await b.sync()
        var shown = try await reactions(b, text)
        XCTAssertEqual(shown, [a.id: Reaction(emoji: "👍", revision: 1)])
        try await a.sync(now: Date() + 120)
        early = await mail.sends(to: c.id).count
        XCTAssertEqual(early, before + 1)
        try await c.sync()
        shown = try await reactions(c, text)
        XCTAssertEqual(shown, [a.id: Reaction(emoji: "👍", revision: 1)])
    }

    // MARK: Missing items

    func testMissingItemConsumesTheReaction() async throws {
        let (a, b, hello) = try await friends()
        let id = try await item(a, hello).id
        try await a.vault.transaction { $0.history[id] = nil }
        try await react(b, "👍", to: hello)
        try await b.sync()
        try await a.sync()
        let state = try await a.state()
        XCTAssertTrue(state.history.isEmpty)
        let sent = try await lastSend(to: a)
        let acks = await mail.acks
        XCTAssertTrue(acks.contains(sent.deliveryID))
        let delivery = try XCTUnwrap(UUID(uuidString: sent.deliveryID))
        XCTAssertEqual(state.receipts[.delivery(sender: b.id, id: delivery)], sent.expiresAt)
    }

    func testReactionListedBeforeItsItemAppliesInTheSameSync() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        await mail.listNewestFirst()
        let direct = ItemReference(author: a.id, message: try await a.exchange.sendText("Hi", to: b.id,
                                                                                        expectedPolicy: .initial))
        let group = try await post("Club", from: a, to: roster)
        try await react(a, "👍", to: direct)
        try await react(a, "🔥", to: group)
        try await a.sync()
        try await b.sync()
        try await c.sync()
        for (phone, reference, emoji) in [(b, direct, "👍"), (b, group, "🔥"), (c, group, "🔥")] {
            let shown = try await reactions(phone, reference)
            XCTAssertEqual(shown, [a.id: Reaction(emoji: emoji, revision: 1)])
        }
    }

    // C gets B's text and reaction before the confirmation that B sent first.
    func testReactionDoesNotWaitForAConfirmationLaterInTheSync() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        let early = try await post("Early", from: a, to: a.state().audience(for: id))
        try await c.verify(b, in: id)
        try await b.verify(c, in: id)
        try await c.sync()
        try await b.sync()
        let roster = try await b.state().audience(for: id)
        let text = try await post("Late", from: b, to: roster)
        for reference in [early, text] { try await react(b, "👍", to: reference) }
        try await b.sync()
        let held = try await reactions(c, early)
        XCTAssertNil(held)
        await mail.listNewestFirst()
        try await c.sync()
        for reference in [early, text] {
            let shown = try await reactions(c, reference)
            XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
        }
    }

    // C has A's text. B's check fails to load once, but B's reaction to that text does not.
    func testReactionDoesNotWaitForAConfirmationThatFailedToLoad() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        let text = try await post("Early", from: a, to: a.state().audience(for: id))
        try await c.verify(b, in: id)
        try await b.verify(c, in: id)
        let checks = try await b.state().groups[id]?.pendingConfirmations.map(\.confirmation) ?? []
        let check = try XCTUnwrap(checks.first { $0.proof.recipient.id == c.id }).deliveryID
        try await c.sync()
        try await b.sync()
        try await react(b, "👍", to: text)
        try await b.sync()

        await mail.hold(check)
        do { try await c.sync(); XCTFail("The check could not be read") } catch Relay.Failure.status(503) {}
        let shown = try await reactions(c, text)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
        await mail.release()
        try await c.sync()
        let compared = try await c.state().compared(by: b.id)
        XCTAssertTrue(compared)
    }

    func testReactionIsHeldWhileItsItemCannotBeRead() async throws {
        for fault in ["fetch", "nextPage"] {
            let all = try await phones()
            let (a, b) = (all[0], all[1])
            let message = try await a.exchange.sendText("Held", to: b.id, expectedPolicy: .initial)
            let text = ItemReference(author: a.id, message: message)
            try await a.sync()
            try await b.vault.transaction { $0.build7Peers = [a.id] }
            try await react(a, "👍", to: text)
            try await a.sync()
            let reaction = try await lastSend(to: b).deliveryID
            await mail.listNewestFirst()
            if fault == "fetch" { await mail.hold(message) } else { await mail.fail(fault) }
            do { try await b.sync(); XCTFail("The item could not be read") } catch {}
            let waiting = try await b.state()
            XCTAssertTrue(waiting.history.isEmpty)
            XCTAssertEqual(waiting.heldEvents?.count, 1, fault)
            var acks = await mail.acks
            XCTAssertEqual(acks, [reaction], fault)
            await mail.release()
            try await b.sync()
            let shown = try await reactions(b, text)
            XCTAssertEqual(shown, [a.id: Reaction(emoji: "👍", revision: 1)], fault)
            acks = await mail.acks
            XCTAssertEqual(acks.count { $0 == reaction }, 1, fault)
            let settled = try await b.state().heldEvents
            XCTAssertEqual(settled?.isEmpty, true, fault)
            try await tearDown()
            await mail.forgetAcks()
        }
    }

    /// B is still downloading A's video when someone who has it reacts, then the two keep talking.
    func testHeldReactionOutlivesAConversationAndAppearsWithItsVideo() async throws {
        for isGroup in [false, true] {
            let relay = ClipRelay()
            let (first, second, third, _) = try await relay.clips.groups.phones(namespaces)
            let all = try [first, second, third].map { phone in
                GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                           relay: try Relay(base: phone.relay.base) { try await relay.respond($0) })
            }
            let (a, reactor) = (all[0], all[isGroup ? 2 : 0])
            var b = all[1]
            let roster = isGroup ? try await club(all) : nil
            let files = try a.vault.videoFiles
            let url = try files.newRecording(reserving: 4_194_277)
            try Data(repeating: 7, count: 4_194_277).write(to: url, options: .completeFileProtection)
            let clip = try files.sealRecording(file: url, id: UUID())
            let message = try await a.exchange.sendVideo(
                clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true),
                to: roster.map { .group($0.id) } ?? .direct(b.id), playback: .once, retention: .saved,
                expectedPolicy: .initial, audience: roster)
            for _ in 0..<8 where try await a.exchange.sync(now: Date()) {}
            if isGroup { for _ in 0..<8 where try await reactor.exchange.sync(now: Date()) {} }
            let reference = ItemReference(author: a.id, message: message)
            let original = try await item(reactor, reference)
            try await react(reactor, "🔥", to: reference)
            try await reactor.sync()
            let sends = await relay.sends
            let delivery = try XCTUnwrap(sends.last { $0.recipient == b.id.relayID }).deliveryID

            try await b.syncPart()
            try await b.vault.transaction { state in
                XCTAssertEqual(state.videoInbox.count, 1)
                for id in state.videoInbox.keys {
                    state.videoInbox[id]?.retry.after = Int64(Date().timeIntervalSince1970 * 1000) + 290_000
                }
            }
            for round in 1...10 {
                for (sender, recipient) in [(reactor, b), (b, reactor)] {
                    if let roster {
                        let audience = try await sender.state().audience(for: roster.id)
                        _ = try await sender.exchange.sendGroup(.text("\(round)"), expected: audience)
                    } else {
                        _ = try await sender.exchange.sendText("\(round)", to: recipient.id, expectedPolicy: .initial)
                    }
                    try await sender.sync()
                    try await recipient.sync()
                }
                if round == 5 {
                    b = GroupPhone(namespace: b.namespace, card: b.card, vault: try Vault(namespace: b.namespace), relay: b.relay)
                }
            }
            let waiting = try await b.state()
            XCTAssertEqual(waiting.history.count, 20, "Every text arrived, and nothing else")
            XCTAssertEqual(waiting.heldEvents?.count, 1)
            var acks = await relay.acks
            XCTAssertEqual(acks.count { $0 == delivery }, 1)

            // The reaction is there the moment the video is.
            try await b.vault.transaction { state in
                for id in state.videoInbox.keys { state.videoInbox[id]?.retry.after = 0 }
            }
            var landed: ChatItem?
            for _ in 0..<8 where landed == nil {
                _ = try await b.exchange.sync(now: Date())
                landed = try await b.state().history.values.first { $0.reference == reference }
            }
            XCTAssertEqual(landed?.content, original.content)
            XCTAssertEqual(landed?.reactions, [reactor.id: Reaction(emoji: "🔥", revision: 1)])
            XCTAssertEqual(landed?.isUnread, true)
            let settled = try await b.state().heldEvents
            XCTAssertEqual(settled?.isEmpty, true)
            try await b.sync()
            acks = await relay.acks
            XCTAssertEqual(acks.count { $0 == delivery }, 1)
            let fetches = await relay.fetches
            XCTAssertEqual(fetches.count { $0 == delivery }, 1)
            try await tearDown()
        }
    }

    func testReactionEndsWhenNothingCanStillBringItsItem() async throws {
        let (a, b, _) = try await friends()
        var held = try await b.state()
        let sent = reaction(Reaction(emoji: "🔥", revision: 1), to: ItemReference(author: a.id, message: UUID()),
                            from: a.id, to: b.id)
        try read(sent, in: &held)
        let contact = try XCTUnwrap(held.contacts[a.id]), owner = try held.enrolled().card, now = clock
        let envelope = Envelope(deliveryID: UUID().relayID, recipient: b.id.relayID, expiresAt: sent.expiresAt, kind: 2,
                                packet: Data([1]), attachmentID: nil, ciphertext: nil, sender: a.id.relayID)
        var downloading = held
        downloading.videoInbox[UUID()] = VideoReceive(sender: contact.card, generation: contact.suspensionGeneration,
                                                      owner: owner, deliveryID: UUID(), envelope: envelope)
        for (state, arriving, isHeld) in [(held, nil, true), (held, [a.id], true), (held, [b.id], false),
                                          (held, [], false), (downloading, [], true)] as [(LocalState, Set<UUID>?, Bool)] {
            var copy = state
            copy.settleEvents(now: now, ready: [], arriving: arriving)
            XCTAssertEqual(copy.heldEvents?.isEmpty, !isHeld)
            XCTAssertEqual(copy.history, state.history)
        }
    }

    func testOnlyTheNewestChoiceIsHeld() async throws {
        let (a, b, hello) = try await friends()
        let full = try await a.state(), text = try XCTUnwrap(full.history.values.first)
        let choices = [Reaction(emoji: "👍", revision: 1), Reaction(emoji: "❤️", revision: 2),
                       Reaction(emoji: nil, revision: 3)]
        for order in [[0, 1], [1, 0], [0, 1, 2], [2, 1, 0], [1, 2, 0], [2, 0, 2]] {
            var state = full
            state.history = [:]
            for index in order { try read(reaction(choices[index], to: hello, from: b.id, to: a.id), in: &state) }
            XCTAssertEqual(state.heldEvents?.count, 1, "\(order)")
            state.history[text.id] = text
            state.settleEvents(now: clock, ready: [])
            XCTAssertEqual(state.heldEvents?.isEmpty, true, "\(order)")
            XCTAssertEqual(state.history[text.id]?.reactions, [b.id: choices[try XCTUnwrap(order.max())]], "\(order)")
        }
        // The item came back and a newer choice reached it before the held one did.
        var state = full
        state.history = [:]
        try read(reaction(choices[1], to: hello, from: b.id, to: a.id), in: &state)
        state.history[text.id] = text
        try read(reaction(choices[2], to: hello, from: b.id, to: a.id), in: &state)
        state.settleEvents(now: clock, ready: [])
        XCTAssertEqual(state.history[text.id]?.reactions, [b.id: choices[2]])
        XCTAssertEqual(state.heldEvents?.isEmpty, true)
    }

    /// A tap on the notification opens the chat of the last one.
    func testHeldReactionsApplyInTheOrderInWhichTheyWereMade() async throws {
        let all = try await phones(), (a, b) = (all[0], all[1]), roster = try await club(all)
        let direct = ItemReference(author: a.id, message: try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial))
        let post = try await post("Club", from: a, to: roster), full = try await a.state(), now = clock
        for groupIsLast in [true, false] {
            var state = full
            state.history = [:]
            try read(reaction(Reaction(emoji: "👍", revision: 1), to: direct, from: b.id, to: a.id, issued: now - (groupIsLast ? 2 : 1)),
                     in: &state, ready: [roster.id])
            try read(reaction(Reaction(emoji: "🔥", revision: 1), to: post, from: b.id, to: a.id, group: roster.id,
                              issued: now - (groupIsLast ? 1 : 2)), in: &state, ready: [roster.id])
            XCTAssertEqual(state.heldEvents?.count, 2)
            state.history = full.history
            state.settleEvents(now: clock, ready: [roster.id])
            XCTAssertEqual(state.heldEvents?.isEmpty, true)
            let last = groupIsLast ? ConversationID.group(roster.id) : .direct(b.id)
            XCTAssertEqual(state.reactionChats, [b.id: last.rowKey()])
        }
    }

    func testHeldReactionsAreLimitedForEachSender() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        var state = try await a.state()
        let now = clock
        // C's is the oldest of all, and must survive anything B sends.
        let quiet = reaction(Reaction(emoji: "👍", revision: 1), to: ItemReference(author: c.id, message: UUID()),
                             from: c.id, to: a.id, issued: now - 10_000)
        try read(quiet, in: &state)
        let flood = (0..<HeldEvent.limit + 5).map { index in
            reaction(Reaction(emoji: "🔥", revision: 1), to: ItemReference(author: b.id, message: UUID()),
                     from: b.id, to: a.id, issued: now - 5_000 + Int64(index))
        }
        for event in flood.reversed() { try read(event, in: &state) }
        let held = try XCTUnwrap(state.heldEvents).values.map(\.event)
        XCTAssertEqual(held.count, HeldEvent.limit + 1)
        XCTAssertTrue(held.contains { $0.deliveryID == quiet.deliveryID })
        XCTAssertEqual(Set(held.filter { $0.sender == b.id }.map(\.deliveryID)), Set(flood.dropFirst(5).map(\.deliveryID)))
        // Nothing larger than an emoji is kept.
        try read(reaction(Reaction(emoji: String(repeating: "👍", count: 4_000), revision: 1),
                          to: ItemReference(author: c.id, message: UUID()), from: c.id, to: a.id), in: &state)
        XCTAssertEqual(state.heldEvents?.count, HeldEvent.limit + 1)
    }

    func testHeldReactionIsCheckedAgainBeforeItApplies() async throws {
        let (a, b, hello) = try await friends()
        let full = try await a.state(), text = try XCTUnwrap(full.history.values.first)
        let sent = reaction(Reaction(emoji: "👍", revision: 1), to: hello, from: b.id, to: a.id)
        var held = full
        held.history = [:]
        try read(sent, in: &held)
        XCTAssertEqual(held.heldEvents?.count, 1)

        var suspended = held
        suspended.suspend(b.id)
        var verifiedAgain = suspended
        verifiedAgain.contacts[b.id] = Contact(card: b.card, isFriend: true, localVerified: true, remoteVerified: true)
        var removed = held
        removed.contacts[b.id] = nil
        for (state, now) in [(suspended, clock), (verifiedAgain, clock), (removed, clock), (held, sent.expiresAt)] {
            var pruned = state
            pruned.pruneEvents(now: now)
            XCTAssertEqual(pruned.heldEvents?.isEmpty, true)
            // The item is back, received again under today's identity.
            var copy = state
            copy.history[text.id] = text
            copy.history[text.id]?.directGeneration = copy.contacts[b.id]?.suspensionGeneration
            let before = copy.history
            copy.settleEvents(now: now, ready: [])
            XCTAssertEqual(copy.history, before)
            XCTAssertEqual(copy.heldEvents?.isEmpty, true)
        }

        // Access can lapse without a new identity. That one is dropped once the inbox is read.
        var unverified = held
        unverified.history[text.id] = text
        unverified.contacts[b.id]?.remoteVerified = false
        unverified.settleEvents(now: clock, ready: [])
        XCTAssertEqual(unverified.heldEvents?.count, 1)
        unverified.settleEvents(now: clock, ready: [], arriving: [])
        XCTAssertEqual(unverified.heldEvents?.isEmpty, true)
        XCTAssertNil(unverified.history[text.id]?.reactions)

        // Its expiry is swept on time.
        var swept = held
        swept.receipts = [:]
        let expiry = Date(timeIntervalSince1970: Double(sent.expiresAt) / 1000)
        let next = try XCTUnwrap(swept.sweepPhotos(at: expiry - 1))
        XCTAssertLessThanOrEqual(next, expiry)
        XCTAssertEqual(swept.heldEvents?.count, 1)
        _ = swept.sweepPhotos(at: expiry)
        XCTAssertEqual(swept.heldEvents?.isEmpty, true)

        held.history[text.id] = text
        held.settleEvents(now: clock, ready: [])
        XCTAssertEqual(held.history[text.id]?.reactions, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    func testHeldGroupReactionNeedsACurrentRosterAndMembership() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let reference = try await post("Here", from: a, to: roster)
        for phone in [b, c] { try await phone.sync() }
        let text = try await item(c, reference)
        let sent = reaction(Reaction(emoji: "👍", revision: 1), to: reference, from: b.id, to: c.id, group: roster.id)
        try await c.vault.transaction { state in
            state.history = [:]
            XCTAssertTrue(try state.acceptEvent(sent, from: b.id, delivery: sent.deliveryID, expiry: sent.expiresAt,
                                                now: sent.issuedAt, ready: [roster.id]))
        }
        func settle(_ state: LocalState, ready: Set<UUID>, arriving: Set<UUID>?) -> ([UUID: Reaction]?, Int?) {
            var copy = state
            copy.history[text.id] = text
            copy.settleEvents(now: clock, ready: ready, arriving: arriving)
            return (copy.history[text.id]?.reactions, copy.heldEvents?.count)
        }
        let held = try await c.state()
        var result = settle(held, ready: [], arriving: [])
        XCTAssertNil(result.0)
        XCTAssertEqual(result.1, 1, "The roster has not refreshed")
        result = settle(held, ready: [roster.id], arriving: nil)
        XCTAssertEqual(result.0, [b.id: Reaction(emoji: "👍", revision: 1)])
        XCTAssertEqual(result.1, 0)

        // B leaves.
        try await b.service.leave(roster.id)
        try await c.service.refresh()
        let without = try await c.state()
        result = settle(without, ready: [roster.id], arriving: [])
        XCTAssertNil(result.0)
        XCTAssertEqual(result.1, 0)

        // C leaves.
        try await c.service.leave(roster.id)
        var left = try await c.state()
        XCTAssertEqual(left.groups[roster.id]?.active, false)
        left.heldEvents = held.heldEvents
        result = settle(left, ready: [], arriving: nil)
        XCTAssertNil(result.0)
        XCTAssertEqual(result.1, 0)
        left.pruneEvents(now: clock)
        XCTAssertEqual(left.heldEvents?.isEmpty, true)
    }

    // The reply to A's upload is lost, but B already has the item.
    func testReactionToAnUncertainUploadWaitsForItsResult() async throws {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let message = try await a.exchange.sendText("Lost", to: b.id, expectedPolicy: .initial)
        let text = ItemReference(author: a.id, message: message)
        await mail.fail("reply")
        do { try await a.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        try await b.sync()
        try await react(b, "👍", to: text)
        try await b.sync()
        let reaction = try await lastSend(to: a).deliveryID
        await mail.fail("reply")
        do { try await a.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        let waiting = try await item(a, text)
        XCTAssertEqual(waiting.status, .queued)
        XCTAssertNil(waiting.reactions)
        let held = try await a.state().heldEvents
        XCTAssertEqual(held?.count, 1)
        let acks = await mail.acks
        XCTAssertTrue(acks.contains(reaction))
        try await a.sync()
        let shown = try await reactions(a, text)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    // MARK: Validation

    func testReactionIsKeptWhileTheClockIsSlowAndAppliedOnceItIsRight() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        try await b.sync()
        let delivery = try await lastSend(to: a).deliveryID
        for _ in 0..<2 {
            do {
                try await a.sync(now: Date() - 360)
                XCTFail("Expected another try later")
            } catch ChatPacket.Failure.wrongClock {}
        }
        var acks = await mail.acks
        XCTAssertFalse(acks.contains(delivery))
        var shown = try await reactions(a, hello)
        XCTAssertNil(shown)
        try await a.sync()
        acks = await mail.acks
        XCTAssertTrue(acks.contains(delivery))
        shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    /// Events a later build might send, or a broken one.
    private func unreadableEvents(about item: ItemReference, from sender: UUID, to recipient: UUID) throws -> [Data] {
        let known = try reaction(Reaction(emoji: "👍", revision: 1), to: item, from: sender, to: recipient).encode()
        let prefix = Data("mirage-chat-event-v1\0".utf8)
        let newer = Data(String(decoding: known, as: UTF8.self).replacingOccurrences(of: "\"reaction\"", with: "\"poll\"").utf8)
        XCTAssertNotEqual(newer, known)
        return [newer, prefix + Data("{}".utf8), prefix]
    }

    func testAnEventThisBuildCannotReadIsAcknowledgedOnceAndTheNextMessageArrives() async throws {
        let (a, b, hello) = try await friends()
        for (index, payload) in try unreadableEvents(about: hello, from: b.id, to: a.id).enumerated() {
            let id = UUID(), expires = clock + Snap.lifetimeMilliseconds
            try await deliver(payload, id: id, expires: expires, from: b, to: a)
            let envelope = try await lastSend(to: a)
            _ = try await b.exchange.sendText("After \(index)", to: a.id, expectedPolicy: .initial)
            try await b.sync()
            for _ in 0..<2 { try await a.sync() }
            let acks = await mail.acks
            XCTAssertEqual(acks.count { $0 == id.relayID }, 1, "\(index)")
            let state = try await a.state()
            XCTAssertTrue(state.history.values.contains { $0.content == .text("After \(index)") }, "\(index)")
            XCTAssertEqual(state.receipts[.delivery(sender: b.id, id: id)], expires, "\(index)")
            // The key that opened it is gone.
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            XCTAssertThrowsError(try engine.open(Packet(kind: envelope.kind, bytes: envelope.packet), from: b.id), "\(index)")
        }
        let shown = try await reactions(a, hello)
        XCTAssertNil(shown)
    }

    func testAnUnreadableEventComesAgainIfItCouldNotBeStored() async throws {
        let (a, b, hello) = try await friends()
        let payload = try XCTUnwrap(unreadableEvents(about: hello, from: b.id, to: a.id).first), id = UUID()
        try await deliver(payload, id: id, expires: clock + Snap.lifetimeMilliseconds, from: b, to: a)
        // Storage fails from the moment the event arrives.
        let full = Mutex(false)
        let vault = try Vault(namespace: a.namespace, beforeCommit: {
            if full.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let relay = try Relay(base: a.relay.base) { [mail] request in
            if request.url?.lastPathComponent == "fetch" { full.withLock { $0 = true } }
            return try await mail.respond(request)
        }
        do {
            try await Exchange(vault: vault, relay: relay).sync(now: Date())
            XCTFail("Out of space")
        } catch CocoaError.fileWriteOutOfSpace {}
        var acks = await mail.acks
        XCTAssertFalse(acks.contains(id.relayID))
        full.withLock { $0 = false }
        let restarted = GroupPhone(namespace: a.namespace, card: a.card, vault: try Vault(namespace: a.namespace), relay: a.relay)
        try await restarted.sync()
        acks = await mail.acks
        XCTAssertEqual(acks.count { $0 == id.relayID }, 1)
    }

    func testForgedEventsNeverApply() async throws {
        let (a, b, hello) = try await friends()
        let state = try await a.state(), now = clock
        let end = now + Snap.lifetimeMilliseconds
        func event(sender: UUID? = nil, recipient: UUID? = nil, issued: Int64? = nil, expires: Int64? = nil,
                   group: UUID? = nil, reference: ItemReference? = nil, revision: UInt64 = 1) -> ChatEvent {
            ChatEvent(deliveryID: UUID(), issuedAt: issued ?? now, expiresAt: expires ?? end, sender: sender ?? b.id,
                      recipient: recipient ?? a.id, groupID: group,
                      kind: .reaction(reference ?? hello, Reaction(emoji: "👍", revision: revision)))
        }
        func accept(_ event: ChatEvent, delivery: UUID? = nil, expiry: Int64? = nil,
                    in state: LocalState) throws -> LocalState {
            var copy = state
            defer { XCTAssertTrue(copy.heldEvents?.isEmpty != false) }
            let finished = try copy.acceptEvent(event, from: b.id, delivery: delivery ?? event.deliveryID,
                                                expiry: expiry ?? end, now: now, ready: [])
            XCTAssertTrue(finished)
            copy.settleEvents(now: now, ready: [], arriving: [])
            return copy
        }
        let applied = try accept(event(), in: state)
        XCTAssertEqual(applied.history.values.first?.reactions, [b.id: Reaction(emoji: "👍", revision: 1)])

        // None of these can be right on any clock, so they are finished with.
        let ahead = event(issued: now + 300_001, expires: end + 300_001)
        for forged in [event(sender: UUID()), event(sender: a.id), event(recipient: UUID()), event(recipient: b.id),
                       event(issued: now - 1), event(expires: end + 1), ahead,
                       event(sender: UUID(), issued: now + 300_001, expires: end + 300_001)] {
            let after = try accept(forged, in: state)
            XCTAssertEqual(after.history, state.history)
        }
        for (delivery, expiry) in [(UUID(), end), (nil, end - 300_001), (nil, end + 1)] {
            let after = try accept(event(), delivery: delivery, expiry: expiry, in: state)
            XCTAssertEqual(after.history, state.history)
        }
        // This one is wrong only if this phone's clock is right. It has to come again.
        XCTAssertThrowsError(try accept(ahead, expiry: ahead.expiresAt, in: state))
        let near = try accept(event(issued: now + 300_000, expires: end + 300_000), expiry: end + 300_000, in: state)
        XCTAssertEqual(near.history, applied.history)

        // Authentic, but not about anything these two people share.
        for stray in [event(group: UUID()), event(reference: ItemReference(author: b.id, message: hello.message)),
                      event(reference: ItemReference(author: a.id, message: UUID())), event(revision: 0)] {
            let after = try accept(stray, in: state)
            XCTAssertEqual(after.history, state.history)
        }

        // Identity and access.
        var suspended = state
        suspended.suspend(b.id)
        var verifiedAgain = suspended
        verifiedAgain.contacts[b.id]?.changed = false
        verifiedAgain.contacts[b.id]?.localVerified = true
        verifiedAgain.contacts[b.id]?.remoteVerified = true
        XCTAssertTrue(verifiedAgain.canMessage(b.id, in: .direct(b.id)))
        var unverified = state
        unverified.contacts[b.id]?.remoteVerified = false
        var removed = state
        removed.contacts[b.id] = nil
        for blocked in [suspended, verifiedAgain, unverified, removed] {
            let after = try accept(event(), in: blocked)
            XCTAssertEqual(after.history, blocked.history)
            let item = try XCTUnwrap(blocked.history.values.first)
            XCTAssertFalse(blocked.canReact(to: item))
        }
    }

    func testPayloadIsPrefixedAndSeparateFromOtherMessages() throws {
        let event = ChatEvent(deliveryID: UUID(), issuedAt: 1, expiresAt: 2, sender: UUID(), recipient: UUID(), groupID: nil,
                              kind: .reaction(ItemReference(author: UUID(), message: UUID()), Reaction(emoji: "👍", revision: 7)))
        let bytes = try event.encode()
        let prefix = Data("mirage-chat-event-v1\0".utf8)
        XCTAssertTrue(bytes.starts(with: prefix))
        let decoded = try XCTUnwrap(ChatEvent.decode(bytes))
        XCTAssertEqual(decoded.kind, event.kind)
        XCTAssertEqual(decoded.deliveryID, event.deliveryID)
        XCTAssertNil(try ChatEvent.decode(bytes.dropFirst(prefix.count)))
        XCTAssertNil(try SnapOpen.decode(bytes))
        XCTAssertThrowsError(try JSONDecoder().decode(ChatPacket.self, from: bytes))
        XCTAssertThrowsError(try ChatEvent.decode(prefix + Data("{}".utf8)))
    }

    func testReactionFromAnotherPersonAboutSomeoneElsesChatChangesNothing() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let message = try await a.exchange.sendText("For B", to: b.id, expectedPolicy: .initial)
        _ = try await a.exchange.sendText("For C", to: c.id, expectedPolicy: .initial)
        for phone in [a, b, c, a] { try await phone.sync() }
        let before = try await a.state().history
        try await deliver(.reaction(ItemReference(author: a.id, message: message), Reaction(emoji: "👍", revision: 1)),
                          from: c, to: a)
        try await a.sync()
        let after = try await a.state().history
        XCTAssertEqual(after, before)
    }

    func testUnsupportedEmojiIsDroppedWithoutFailingTheSync() async throws {
        let (a, b, hello) = try await friends()
        for emoji in ["hi", "", "👍👍", String(repeating: "👍", count: 40)] {
            let id = try await deliver(.reaction(hello, Reaction(emoji: emoji, revision: 9)), from: b, to: a)
            try await a.sync()
            let shown = try await reactions(a, hello)
            XCTAssertNil(shown)
            let acks = await mail.acks
            XCTAssertTrue(acks.contains(id.relayID))
        }
        try await react(b, "👍", to: hello)
        for phone in [b, a] { try await phone.sync() }
        let shown = try await reactions(a, hello)
        XCTAssertEqual(shown, [b.id: Reaction(emoji: "👍", revision: 1)])
    }

    func testIdentityChangeCancelsAPreparedReaction() async throws {
        let (a, b, hello) = try await friends()
        try await react(b, "👍", to: hello)
        await mail.interceptSend { throw URLError(.notConnectedToInternet) }
        do { try await b.sync(); XCTFail("Offline") } catch URLError.notConnectedToInternet {}
        let frozen = try await b.state()
        XCTAssertNotNil(frozen.pendingEvents?.values.first?.packet)
        let key = try XCTUnwrap(frozen.pendingEvents?.keys.first)
        // The same card verified again starts a new session. This packet belongs to the old one.
        try await b.vault.transaction { state in
            let records = state.records
            state.suspend(a.id)
            state.records = records
            state.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
            let account = try state.enrolled(), now = Int64(Date().timeIntervalSince1970 * 1000)
            XCTAssertNil(try state.prepareEvent(key, account: account, ready: [], now: now))
        }
        let before = await mail.sends.count
        try await b.sync()
        let after = await mail.sends.count
        XCTAssertEqual(after, before)
        let state = try await b.state()
        XCTAssertEqual(state.pendingEvents?.isEmpty, true)
    }

    func testGroupReactionNeedsTheSessionAndTrustItWasQueuedWith() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let text = try await post("Trust", from: a, to: roster)
        try await b.sync()
        try await react(b, "👍", to: text)
        let state = try await b.state(), account = try state.enrolled(), now = clock
        func prepared(_ state: LocalState, for peer: GroupPhone) throws -> Envelope? {
            var copy = state
            let key = PendingEvent.reactionKey(text, in: .group(roster.id), for: peer.id)
            XCTAssertNotNil(copy.pendingEvents?[key])
            return try copy.prepareEvent(key, account: account, ready: [roster.id], now: now)
        }
        for peer in [a, c] { XCTAssertNotNil(try prepared(state, for: peer)) }

        // A new check that has not left yet. C could not accept anything before it.
        try await Pairing(vault: b.vault, relay: b.relay).resend(c.card, in: roster.id)
        let unconfirmed = try await b.state()
        XCTAssertNil(try prepared(unconfirmed, for: c))
        XCTAssertNotNil(try prepared(unconfirmed, for: a))

        // The receipt that completes a friend link must arrive first too.
        var linking = state
        let receipt = FriendDelivery(owner: b.card, peer: a.card,
                                     peerGeneration: try XCTUnwrap(state.contacts[a.id]).suspensionGeneration,
                                     requestID: UUID(), deliveryID: UUID(), expiresAt: now + 1_000,
                                     packet: Packet(kind: 2, bytes: Data([1])), isAcknowledgement: true)
        linking.friendOutbox[receipt.deliveryID] = receipt
        XCTAssertNil(try prepared(linking, for: a))
        XCTAssertNotNil(try prepared(linking, for: c))

        // A queued choice that is no longer this person's own is never sent.
        var changed = state
        let chosen = try XCTUnwrap(changed.history.values.first).id
        changed.keep(Reaction(emoji: "🔥", revision: 2), from: b.id, on: chosen)
        for peer in [a, c] { XCTAssertNil(try prepared(changed, for: peer)) }
        changed.pruneEvents(now: now)
        XCTAssertEqual(changed.pendingEvents?.isEmpty, true)

        // The same card, verified again, starts a new session.
        var restarted = state
        restarted.suspend(a.id)
        restarted.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
        let item = try XCTUnwrap(restarted.history.values.first)
        XCTAssertTrue(restarted.canView(item))
        XCTAssertNil(try prepared(restarted, for: a))
        restarted.pruneEvents(now: now)
        XCTAssertEqual(restarted.pendingEvents?.values.map(\.peer), [c.id])
    }

    // MARK: Membership

    func testOnlyPeopleWhoWereThereForAnItemCanReactToIt() async throws {
        let all = try await phones()
        let (a, b, c, d) = (all[0], all[1], all[2], all[3])
        let roster = try await club(all)
        let text = try await post("Before", from: a, to: roster)
        for phone in [b, c] { try await phone.sync() }

        // D joins later. C leaves and returns, so its old copy is from another membership.
        try await a.service.remove(c.id, from: roster)
        try await a.sync()
        let reduced = try await a.state().audience(for: roster.id)
        try await a.service.replace(reduced, peers: [b.id, c.id, d.id])
        for phone in [d, c, b] { try await phone.service.refresh() }
        // C and D never compare.
        try await b.verify(c, in: roster.id)
        try await b.verify(d, in: roster.id)
        for phone in [b, c, d] { try await phone.sync() }
        try await c.verify(b, in: roster.id)
        try await d.verify(b, in: roster.id)
        for phone in [c, d, a, b] { try await phone.sync() }
        let current = try await a.state().audience(for: roster.id)
        XCTAssertEqual(current.members.count, 4)

        let returned = try await c.state()
        let old = try await item(c, text)
        XCTAssertTrue(returned.canView(old))
        XCTAssertFalse(returned.canReact(to: old))
        for outsider in [c, d] {
            try await deliver(.reaction(text, Reaction(emoji: "😢", revision: 1)), from: outsider, to: a, group: roster.id)
            try await deliver(.reaction(text, Reaction(emoji: "😢", revision: 1)), from: outsider, to: b, group: roster.id)
        }
        for phone in [a, b] {
            try await phone.sync()
            let shown = try await reactions(phone, text)
            XCTAssertNil(shown)
        }

        // The others are not told about something from before they joined.
        let before = await mail.sends.count
        try await react(b, "👍", to: text)
        try await b.sync()
        let sent = await mail.sends.dropFirst(before)
        XCTAssertEqual(sent.map(\.recipient), [a.id.relayID])
        let later = try await post("After", from: a, to: current)
        for phone in [b, c, d] { try await phone.sync() }
        try await react(d, "🔥", to: later)
        for phone in [d, a, b, c] { try await phone.sync() }
        for phone in all {
            let shown = try await reactions(phone, later)
            XCTAssertEqual(shown, [d.id: Reaction(emoji: "🔥", revision: 1)])
        }
    }

    func testGroupReactionWaitsForACurrentRosterAndStopsAtDeparture() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let text = try await post("Here", from: a, to: roster)
        for phone in [b, c] { try await phone.sync() }
        let now = clock
        let event = ChatEvent(deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                              sender: b.id, recipient: c.id, groupID: roster.id,
                              kind: .reaction(text, Reaction(emoji: "👍", revision: 1)))
        let state = try await c.state()
        func accept(_ state: LocalState, ready: Set<UUID>) throws -> ([UUID: Reaction]?, Int) {
            var copy = state
            XCTAssertTrue(try copy.acceptEvent(event, from: b.id, delivery: event.deliveryID, expiry: event.expiresAt,
                                               now: now, ready: ready))
            return (copy.history.values.first?.reactions, copy.heldEvents?.count ?? 0)
        }
        let stale = try accept(state, ready: [])
        XCTAssertNil(stale.0)
        XCTAssertEqual(stale.1, 1)
        let current = try accept(state, ready: [roster.id])
        XCTAssertEqual(current.0, [b.id: Reaction(emoji: "👍", revision: 1)])
        XCTAssertEqual(current.1, 0)
        var suspended = state
        suspended.suspend(b.id)
        let blocked = try accept(suspended, ready: [roster.id])
        XCTAssertNil(blocked.0)
        XCTAssertEqual(blocked.1, 0)

        // B's choice is queued before it leaves. Leaving cancels it.
        try await react(b, "👍", to: text)
        let queued = try await b.state()
        XCTAssertEqual(queued.pendingEvents?.count, 2)
        let key = try XCTUnwrap(queued.pendingEvents?.keys.first)
        var unready = queued
        XCTAssertNil(try unready.prepareEvent(key, account: queued.enrolled(), ready: [], now: now))
        try await b.service.leave(roster.id)
        let before = await mail.sends.count
        try await b.sync()
        let left = try await b.state()
        XCTAssertEqual(left.pendingEvents?.isEmpty, true)
        XCTAssertTrue(left.history.values.allSatisfy { !left.canReact(to: $0) })
        let after = await mail.sends.count
        XCTAssertEqual(after, before)
        // One that a modified client sends anyway is ignored once C knows.
        try await deliver(.reaction(text, Reaction(emoji: "😢", revision: 2)), from: b, to: c, group: roster.id)
        try await c.sync()
        let shown = try await reactions(c, text)
        XCTAssertNil(shown)
    }

    func testAuthorsDepartureLeavesTheItemOpenToThoseWhoStay() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let text = try await post("Goodbye", from: b, to: roster)
        for phone in [a, c] { try await phone.sync() }
        try await b.service.leave(roster.id)
        for phone in [a, c] { try await phone.sync() }
        let before = await mail.sends.count
        try await react(c, "😢", to: text)
        for phone in [c, a] { try await phone.sync() }
        let shown = try await reactions(a, text)
        XCTAssertEqual(shown, [c.id: Reaction(emoji: "😢", revision: 1)])
        let sent = await mail.sends.dropFirst(before)
        XCTAssertEqual(sent.map(\.recipient), [a.id.relayID])
    }

    // MARK: Emoji

    func testEmojiValidation() {
        XCTAssertEqual(Emoji.defaults, ["❤️", "😂", "👍", "😮", "😢", "🔥"])
        for emoji in Emoji.defaults + ["👍🏽", "👨‍👩‍👧‍👦", "🇺🇸", "1️⃣", "#️⃣", "☝🏽", "©️", "🏳️‍🌈", "❤️‍🔥", "👁️‍🗨️", "🕵🏽‍♂️",
                                       "🫱🏻‍🫲🏿", "👩🏽‍❤️‍💋‍👨🏽", "🏴󠁧󠁢󠁥󠁮󠁧󠁿", "🏴‍☠️"] {
            XCTAssertTrue(Emoji.isValid(emoji), emoji)
        }
        let combined = "👍" + String(repeating: "\u{301}", count: 3)
        let long = "👍" + String(repeating: "\u{200D}👍", count: 9)
        XCTAssertEqual(combined.count, 1)
        XCTAssertEqual(long.count, 1)
        XCTAssertGreaterThan(long.utf8.count, 64)
        for text in ["", "a", "1", "👍👍", "👍 ", " 👍", "1\u{FE0F}", "\u{1F1FA}", "\u{1F1FA}\u{FE0F}", "👍\u{200D}", "\u{200D}",
                     "\u{FE0F}", "❤", "🍕🏽", "é", "🏴\u{E0067}", "\n", combined, long] {
            XCTAssertFalse(Emoji.isValid(text), text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        }
    }
}
