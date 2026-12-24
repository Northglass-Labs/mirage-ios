import SignalKit
import XCTest
@testable import Mirage

@MainActor
final class GroupEmojiTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    private var clock: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func phones() async throws -> [GroupPhone] {
        let (a, b, c, d) = try await mail.groups.phones(namespaces)
        return try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
    }

    private func club(_ all: [GroupPhone], icon: String?) async throws -> UUID {
        let (a, b, c) = (all[0], all[1], all[2])
        let id = try await a.service.create(title: "Club", icon: icon, peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        for phone in [b, c, b, a] { try await phone.sync() }
        return id
    }

    private func icons(_ group: UUID, on phones: [GroupPhone]) async throws -> [String?] {
        var icons: [String?] = []
        for phone in phones { icons.append(try await phone.state().groups[group]?.emoji) }
        return icons
    }

    private func choose(_ emoji: String?, for group: UUID, on phone: GroupPhone, at time: Int64? = nil) async throws {
        let now = time ?? clock
        try await phone.vault.transaction { try $0.setGroupIcon(emoji, for: group, now: now) }
    }

    func testAGroupStartsWithItsIconAndAnyoneCanChangeIt() async throws {
        let all = Array(try await phones().prefix(3)), a = all[0], b = all[1], c = all[2]
        let group = try await club(all, icon: "⛵️")
        var shown = try await icons(group, on: all)
        XCTAssertEqual(shown, ["⛵️", "⛵️", "⛵️"])

        try await choose("🏕️", for: group, on: b)
        try await b.sync()
        let sent = await mail.sends.suffix(2)
        XCTAssertEqual(Set(sent.map(\.recipient)), [a.id.relayID, c.id.relayID])
        XCTAssertTrue(sent.allSatisfy { $0.alert == nil }, "Nobody is notified")
        for phone in [a, c] { try await phone.sync() }
        shown = try await icons(group, on: all)
        XCTAssertEqual(shown, ["🏕️", "🏕️", "🏕️"])

        try await choose(nil, for: group, on: c)
        for phone in [c, a, b] { try await phone.sync() }
        shown = try await icons(group, on: all)
        XCTAssertEqual(shown, [nil, nil, nil])
        let left = try await c.state().pendingMarks
        XCTAssertTrue(left?.isEmpty != false)
    }

    func testAMissedChangeComesWithTheNextMessage() async throws {
        let all = try await phones(), a = all[0], b = all[1], c = all[2]
        let group = try await club(all, icon: nil)
        try await choose("🏕️", for: group, on: a)
        // It never left this phone.
        try await a.vault.transaction { $0.pendingMarks = nil }
        for phone in [a, b] { try await phone.sync() }
        var shown = try await icons(group, on: [b, c])
        XCTAssertEqual(shown, [nil, nil])
        let roster = try await a.state().audience(for: group)
        _ = try await a.exchange.sendGroup(.text("Hello"), expected: roster)
        for phone in [a, b, c] { try await phone.sync() }
        shown = try await icons(group, on: [b, c])
        XCTAssertEqual(shown, ["🏕️", "🏕️"])
    }

    func testSomeoneAddedLaterGetsTheIcon() async throws {
        let all = try await phones(), a = all[0], d = all[3]
        let group = try await club(all, icon: "⛵️")
        try await choose("🏕️", for: group, on: a)
        for phone in all.prefix(3) { try await phone.sync() }
        let roster = try await a.state().audience(for: group)
        try await a.service.replace(roster, peers: [all[1].id, all[2].id, d.id])
        try await d.service.refresh()
        let shown = try await icons(group, on: [d])
        XCTAssertEqual(shown, ["🏕️"])
    }

    func testPhonesAgreeWhateverTheOrder() {
        let now = clock
        let first = GroupEmoji(emoji: "⛵️", at: now - 2), second = GroupEmoji(emoji: "🏕️", at: now - 1)
        let rival = GroupEmoji(emoji: "🎉", at: now - 1), none = GroupEmoji(emoji: nil, at: now)
        for (one, other) in [(first, second), (second, rival), (rival, none)] {
            XCTAssertEqual(GroupEmoji.newer(one, than: other, now: now), GroupEmoji.newer(other, than: one, now: now))
        }
        XCTAssertEqual(GroupEmoji.newer(none, than: rival, now: now), none)
        XCTAssertEqual(GroupEmoji.newer(nil, than: first, now: now), first)
        // Text, or a clock that would win for ever.
        for bad in [GroupEmoji(emoji: "Hi", at: now), GroupEmoji(emoji: "", at: now), GroupEmoji(emoji: "🎉", at: .max)] {
            XCTAssertEqual(GroupEmoji.newer(bad, than: first, now: now), first)
            XCTAssertNil(GroupEmoji.newer(bad, than: nil, now: now))
        }
    }

    func testOnlyAMemberCanChangeIt() async throws {
        let all = try await phones(), a = all[0], b = all[1], d = all[3]
        let group = try await club(all, icon: "⛵️"), now = clock
        for (sender, expected) in [(d, "⛵️"), (b, "🏕️")] {
            let event = ChatEvent(deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                                  sender: sender.id, recipient: a.id, groupID: group,
                                  kind: .marks([], icon: GroupEmoji(emoji: "🏕️", at: now)))
            try await a.vault.transaction { state in
                _ = try state.acceptEvent(event, from: sender.id, delivery: event.deliveryID, expiry: event.expiresAt,
                                          now: now, ready: [group])
            }
            let shown = try await icons(group, on: [a])
            XCTAssertEqual(shown, [expected])
        }
        do { try await choose("Hi", for: group, on: a); XCTFail("Not an emoji") } catch GroupService.Failure.conflict {}
        do { try await choose("🎉", for: UUID(), on: a); XCTFail("No such group") } catch GroupService.Failure.conflict {}
    }

    func testAGroupFromAnEarlierBuildHasNone() async throws {
        let all = try await phones(), group = try await club(all, icon: nil)
        let state = try await all[1].state(), stored = try XCTUnwrap(state.groups[group])
        let json = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
        XCTAssertFalse(json.contains("icon"))
        XCTAssertNil(try JSONDecoder().decode(GroupState.self, from: Data(json.utf8)).icon)
    }
}
