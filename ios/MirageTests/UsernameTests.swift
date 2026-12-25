import SignalKit
import XCTest
@testable import Mirage

@MainActor
final class UsernameTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func phones() async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupPhone) {
        let (a, b, c, d) = try await mail.groups.phones(namespaces)
        let all = try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
        return (all[0], all[1], all[2], all[3])
    }

    private func call(_ phone: GroupPhone, _ name: String) async throws {
        try await Pairing(vault: phone.vault, relay: phone.relay).setUsername(name)
    }

    private func names(of person: GroupPhone, on phones: [GroupPhone]) async throws -> [String?] {
        var names: [String?] = []
        for phone in phones { names.append(try await phone.state().name(of: person.id)) }
        return names
    }

    func testTheNewestOneWinsInAnyOrder() {
        let now: Int64 = 1_000_000
        let guess = Username(name: "Sam", at: Username.hearsay), first = Username(name: "Sammy", at: now - 2)
        let second = Username(name: "River", at: now - 1), rival = Username(name: "Zoe", at: now - 1)
        for (one, other) in [(guess, first), (first, second), (second, rival)] {
            XCTAssertEqual(Username.newer(one, than: other, now: now), other)
            XCTAssertEqual(Username.newer(other, than: one, now: now), other)
        }
        for bad in [Username(name: "", at: now), Username(name: "A\nB", at: now), Username(name: "Al", at: .max),
                    Username(name: "Al", at: 0), Username(name: String(repeating: "A", count: 46), at: now)] {
            XCTAssertEqual(Username.newer(bad, than: first, now: now), first)
            XCTAssertNil(Username.newer(bad, than: nil, now: now))
        }
    }

    func testANicknameStaysUntilItIsCleared() async throws {
        let (a, b, _, _) = try await phones()
        // B can only answer someone who has written before.
        try await call(a, "Avery")
        try await call(b, "Blake")
        for phone in [a, b, a] { try await phone.sync() }
        var state = try await a.state()
        try state.setNickname("  Bee ", for: b.card)
        XCTAssertEqual(state.name(of: b.id), "Bee")
        XCTAssertEqual(Inbox(state).friends.first { $0.id == b.id }?.username, "Blake")
        for same in ["", "  ", "Blake"] {
            try state.setNickname("Bee", for: b.card)
            try state.setNickname(same, for: b.card)
            XCTAssertEqual(state.name(of: b.id), "Blake")
            XCTAssertNil(state.friendNames?[b.id], "A later username must show")
        }
        XCTAssertThrowsError(try state.setNickname(String(repeating: "A", count: 46), for: b.card))
        XCTAssertThrowsError(try state.setNickname("Bee", for: Card(id: b.id, identityKey: a.card.identityKey)))
    }

    func testChoosingOne() async throws {
        let (a, b, _, _) = try await phones()
        for bad in ["", "   ", "A\nB", String(repeating: "A", count: 46)] {
            do {
                try await call(a, bad)
                XCTFail("Accepted \(bad)")
            } catch Pairing.Failure.invalidInvite {}
        }
        var state = try await a.state()
        XCTAssertNil(Inbox(state).username)
        XCTAssertNil(state.pendingMarks)
        try await call(a, "  Avery ")
        state = try await a.state()
        XCTAssertEqual(Inbox(state).username, "Avery")
        XCTAssertEqual(state.pendingMarks?.values.filter { $0.peer == b.id && $0.tellsName == true }.count, 1)

        // The same one again isn't news.
        let chosen = state.username
        try await call(a, "Avery")
        state = try await a.state()
        XCTAssertEqual(state.username, chosen)
        // A clock that was set back doesn't keep the old one alive.
        try state.setUsername("Ave", now: 5)
        XCTAssertEqual(state.username, Username(name: "Ave", at: try XCTUnwrap(chosen).at + 1))
    }

    func testAGroupHasNamesAndWorksWithoutAnyCheck() async throws {
        let (a, b, c, d) = try await phones()
        try await a.vault.transaction { state in
            state.adopt(hearsay: "Blair", for: b.id)
            state.friendNames = [b.id: "B from work"]
        }
        try await call(a, "Avery")
        let group = try await a.service.create(title: "Trip", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.sync() }
        var shown = try await names(of: b, on: [a, c])
        XCTAssertEqual(shown, ["B from work", "Blair"], "A nickname stays on the phone that gave it")
        shown = try await names(of: a, on: [b, c])
        XCTAssertEqual(shown, ["Avery", "Avery"])
        shown = try await names(of: c, on: [a, b])
        XCTAssertEqual(shown, [nil, nil])

        // They say it themselves, to people they know only from here.
        try await call(b, "Blake")
        try await call(c, "Casey")
        for phone in [b, c, a, b, c] { try await phone.sync() }
        shown = try await names(of: b, on: [a, c])
        XCTAssertEqual(shown, ["B from work", "Blake"])
        shown = try await names(of: c, on: [a, b])
        XCTAssertEqual(shown, ["Casey", "Casey"])

        // Nobody compared, and everyone hears everyone.
        for phone in [a, b, c] {
            let state = try await phone.state()
            XCTAssertTrue(state.groups[group]?.proofs.isEmpty == true)
            XCTAssertTrue(Inbox(state).groups.first?.canSend == true)
            _ = try await phone.exchange.sendGroup(.text("From \(phone.id)"), expected: state.audience(for: group))
        }
        for phone in [a, b, c, a, b, c] { try await phone.sync() }
        for phone in [a, b, c] {
            let state = try await phone.state(), details = try XCTUnwrap(GroupDetails(group, state: state))
            XCTAssertEqual(state.history.values.filter { state.canView($0) }.count, 3)
            if phone.id != a.id { XCTAssertTrue(details.members.allSatisfy { !$0.compared || $0.id == a.id }) }
        }

        // Someone who joins later hears the names of the others, and tells theirs.
        try await call(d, "Drew")
        try await a.service.replace(a.state().audience(for: group), peers: [b.id, c.id, d.id])
        for phone in [d, b, c, d, a, b, c] { try await phone.sync() }
        shown = try await names(of: d, on: [a, b, c])
        XCTAssertEqual(shown, ["Drew", "Drew", "Drew"])
        shown = try await names(of: c, on: [d])
        XCTAssertEqual(shown, ["Casey"])
    }

    func testAMemberWithoutKeysIsTriedAgain() async throws {
        let (a, b, c, _) = try await phones()
        let group = try await a.service.create(title: "Trip", peers: [b.id, c.id])
        await mail.groups.fail("noKeys")
        try await b.sync()
        var state = try await b.state()
        // One of the two had none.
        XCTAssertThrowsError(try state.audience(for: group))
        XCTAssertEqual(Inbox(state).groups.first?.canSend, false)
        XCTAssertNil(try XCTUnwrap(Inbox(state).groups.first).keyProblem, "There is nothing for anyone to do")
        try await b.sync()
        state = try await b.state()
        XCTAssertNoThrow(try state.audience(for: group))
    }

    func testAComparisonInOneGroupCountsInAll() async throws {
        let (a, b, c, _) = try await phones()
        let first = try await a.service.create(title: "Trip", peers: [b.id, c.id])
        let second = try await a.service.create(title: "Club", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.sync() }
        try await b.verify(c, in: first)
        let state = try await b.state()
        for group in [first, second] {
            let person = try XCTUnwrap(GroupDetails(group, state: state)?.members.first { $0.id == c.id })
            XCTAssertTrue(person.compared)
        }
        XCTAssertEqual(state.groups[second]?.pendingConfirmations.count, 1, "Build 9 needs one for every group")
        for phone in [b, c] { try await phone.sync() }
        let other = try await c.state()
        XCTAssertTrue(other.compared(by: b.id))
        XCTAssertFalse(other.compared(with: b.id))

        // Also for a membership that begins later, unless their phone says it doesn't need one.
        let third = try await a.service.create(title: "Late", peers: [b.id, c.id])
        try await a.service.replace(a.state().audience(for: first), peers: [b.id])
        for phone in [b, c] { try await phone.sync() }
        try await a.service.replace(a.state().audience(for: first), peers: [b.id, c.id])
        for phone in [c, b, c] { try await phone.sync() }
        let later = try await c.state()
        for group in [first, third] {
            XCTAssertEqual(later.groups[group]?.proofs.map(\.sender.id), [b.id])
            XCTAssertEqual(later.groups[group]?.proofs.first?.recipient, later.groups[group]?.roster.member(c.id))
        }
        try await call(c, "Casey")
        for phone in [c, b] { try await phone.sync() }
        let fourth = try await a.service.create(title: "Later", peers: [b.id, c.id])
        for phone in [b, c, b, c] { try await phone.sync() }
        let latest = try await c.state()
        XCTAssertEqual(latest.groups[fourth]?.proofs, [])

        // A different key ends it.
        try await b.vault.transaction { $0.suspend(c.id) }
        let changed = try await b.state()
        XCTAssertFalse(changed.compared(with: c.id))
        XCTAssertThrowsError(try changed.audience(for: first))
        XCTAssertEqual(Inbox(changed).groups.first { $0.id == first }?.keyProblem, .changed)
    }
}
