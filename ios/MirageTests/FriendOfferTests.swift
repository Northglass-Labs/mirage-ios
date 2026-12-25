import SignalKit
import XCTest
@testable import Mirage

/// Asking someone from a group to be friends.
@MainActor
final class FriendOfferTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    /// B and C know each other only from the group that A made.
    private func club(named: Bool = true) async throws -> (a: GroupPhone, b: GroupPhone, c: GroupPhone, group: UUID) {
        let phones = try await mail.groups.phones(namespaces)
        let all = try [phones.0, phones.1, phones.2].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
        if named {
            for (phone, name) in zip(all, ["Avery", "Blake", "Casey"]) {
                try await Pairing(vault: phone.vault, relay: phone.relay).setUsername(name)
            }
        }
        let group = try await all[0].service.create(title: "Lake trip", peers: [all[1].id, all[2].id])
        for _ in 0..<3 { for phone in all { try await phone.sync() } }
        return (all[0], all[1], all[2], group)
    }

    private func offer(_ from: GroupPhone, _ to: GroupPhone, _ group: UUID, at date: Date? = nil) async throws {
        let time = date.map { Int64($0.timeIntervalSince1970 * 1000) } ?? now
        try await from.vault.transaction { try $0.offerFriendship(to: to.id, in: group, now: time) }
    }

    private func decide(_ phone: GroupPhone, _ approve: Bool) async throws {
        let state = try await phone.state()
        let review = try XCTUnwrap(FriendRequests(state).incoming.first)
        try await Pairing(vault: phone.vault, relay: phone.relay).decide(review.reviewID, approve: approve)
    }

    func testAYesConnectsBoth() async throws {
        let (_, b, c, group) = try await club()
        try await offer(b, c, group)
        try await offer(b, c, group)
        var asking = try await b.state()
        XCTAssertEqual(FriendRequests(asking).asked, [c.id: "Casey"])
        XCTAssertEqual(asking.pendingEvents?.count, 1, "Asking twice is one question")
        try await b.sync()
        try await c.sync()
        let asked = try await c.state(), review = try XCTUnwrap(FriendRequests(asked).incoming.first)
        XCTAssertEqual(review.name, "Blake")
        XCTAssertEqual(review.origin, "From Lake trip")
        XCTAssertTrue(FriendRequests(asked).invites.isEmpty, "It isn’t a link to show or cancel")
        XCTAssertFalse(asked.hasOpenFriendInvite(now: now))
        XCTAssertFalse(asked.canMessage(b.id, in: .direct(b.id)))

        try await decide(c, true)
        _ = try await c.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        for phone in [c, b, c] { try await phone.sync() }
        asking = try await b.state()
        let answered = try await c.state()
        XCTAssertTrue(asking.canMessage(c.id, in: .direct(c.id)))
        XCTAssertTrue(answered.canMessage(b.id, in: .direct(b.id)))
        XCTAssertEqual(asking.history.values.filter { $0.conversation == .direct(c.id) }.map(\.content), [.text("Hi")])
        XCTAssertEqual(answered.friendWaits?.isEmpty, true)
        XCTAssertTrue(FriendRequests(asking).isEmpty && FriendRequests(answered).isEmpty)
        XCTAssertFalse(asking.compared(with: c.id), "Nobody compared anything")
    }

    func testANoStaysOnThisPhone() async throws {
        let (_, b, c, group) = try await club()
        try await offer(b, c, group)
        try await b.sync()
        try await c.sync()
        try await decide(c, false)
        let declined = try await c.state()
        XCTAssertTrue(declined.friendOutbox.isEmpty && FriendRequests(declined).isEmpty)
        XCTAssertEqual(declined.friendInvites?.isEmpty, true)
        for phone in [c, b] { try await phone.sync() }
        let asking = try await b.state()
        XCTAssertEqual(FriendRequests(asking).outgoing.count, 1, "It looks as if nobody answered")
        XCTAssertFalse(asking.canMessage(c.id, in: .direct(c.id)))
        XCTAssertTrue(asking.canMessage(c.id, in: .group(group)))
        // The one who declined can still change their mind.
        try await offer(c, b, group)
        for phone in [c, b, c, b] { try await phone.sync() }
        let (one, other) = (try await b.state(), try await c.state())
        XCTAssertTrue(one.contacts[c.id]?.canSend == true && other.contacts[b.id]?.canSend == true)
    }

    /// The relay would learn of it, for an answer that nobody gets.
    func testANoToAnOfferClaimsNoBundle() async throws {
        let (_, b, c, group) = try await club()
        try await offer(b, c, group)
        try await b.sync()
        try await c.sync()
        try await c.vault.startSession(with: b.vault, tooLongUnanswered)
        let before = await mail.groups.bundles.claims.count
        try await decide(c, false)
        let after = await mail.groups.bundles.claims.count, state = try await c.state()
        XCTAssertEqual(after, before)
        XCTAssertTrue(FriendRequests(state).isEmpty)
    }

    func testTwoOffersThatCrossAreAYes() async throws {
        let (_, b, c, group) = try await club()
        try await offer(b, c, group)
        try await offer(c, b, group)
        for _ in 0..<3 { for phone in [b, c] { try await phone.sync() } }
        for (phone, peer) in [(b, c), (c, b)] {
            let state = try await phone.state()
            XCTAssertEqual(state.contacts[peer.id]?.canSend, true)
            XCTAssertTrue(FriendRequests(state).isEmpty)
            XCTAssertTrue(state.friendWaits?.isEmpty != false)
        }
    }

    func testAnOfferThatCrossesALinkIsAYes() async throws {
        let (_, b, c, group) = try await club()
        let url = try await Pairing(vault: b.vault, relay: b.relay).issueLink(now: now, note: "")
        try await offer(b, c, group)
        try await Pairing(vault: c.vault, relay: c.relay).request(FriendLink.parse(url, origin: b.relay.base, now: now))
        for _ in 0..<3 { for phone in [c, b] { try await phone.sync() } }
        for (phone, peer) in [(b, c), (c, b)] {
            let state = try await phone.state()
            XCTAssertEqual(state.contacts[peer.id]?.canSend, true)
            XCTAssertTrue(FriendRequests(state).isEmpty)
        }
    }

    /// B asked C in the group. C's link request arrives while B can't write to C. That is a yes from both all the same,
    /// so the next sync that gets a bundle of C's answers it.
    func testALinkRequestThatCouldNotBeAnsweredAtOnceIsAnsweredLater() async throws {
        let (_, b, c, group) = try await club()
        let url = try await Pairing(vault: b.vault, relay: b.relay).issueLink(now: now, note: "")
        try await offer(b, c, group)
        try await c.vault.transaction { $0.records.forgetSession(with: b.id) }
        try await Pairing(vault: c.vault, relay: c.relay).request(FriendLink.parse(url, origin: b.relay.base, now: now))
        let request = try await c.vault.inspect { state, _ in try XCTUnwrap(state.friendOutbox.values.first) }
        try await b.vault.receive(request, from: c.vault)
        var state = try await b.state()
        XCTAssertEqual(state.contacts[c.id]?.canSend, false)
        XCTAssertEqual(FriendRequests(state).incoming.count, 1)
        for phone in [b, c, b] { try await phone.sync() }
        state = try await b.state()
        let other = try await c.state()
        XCTAssertTrue(state.contacts[c.id]?.canSend == true && other.contacts[b.id]?.canSend == true)
        XCTAssertTrue(FriendRequests(state).isEmpty && FriendRequests(other).isEmpty)
    }

    func testAskingSomeoneWhoAskedFirstIsAYes() async throws {
        let (_, b, c, group) = try await club()
        try await offer(b, c, group)
        try await b.sync()
        try await c.sync()
        try await offer(c, b, group)
        let state = try await c.state()
        XCTAssertEqual(state.contacts[b.id]?.canSend, true)
        XCTAssertTrue(state.pendingEvents?.isEmpty != false)
    }

    func testAFriendWhoRemovedThisPhoneCanComeBack() async throws {
        let (_, b, c, group) = try await club()
        try await offer(b, c, group)
        try await b.sync()
        try await c.sync()
        try await decide(c, true)
        for phone in [c, b, c] { try await phone.sync() }
        try await Pairing(vault: b.vault, relay: b.relay).removeFriend(c.card)
        var removed = try await b.state()
        XCTAssertEqual(removed.silencedPeople, [c.id: [group]])
        try await offer(b, c, group)
        removed = try await b.state()
        XCTAssertEqual(removed.silencedPeople, [:], "Their answer may ring")
        for phone in [b, c, b, c] { try await phone.sync() }
        let state = try await b.state()
        XCTAssertEqual(state.contacts[c.id]?.canSend, true, "They never stopped being friends on the other phone")
    }

    func testOnlySomeoneOnBuild10CanBeAsked() async throws {
        let (_, b, c, group) = try await club(named: false)
        try await Pairing(vault: b.vault, relay: b.relay).setUsername("Blake")
        do {
            try await offer(b, c, group)
            XCTFail("They would never see it")
        } catch Pairing.Failure.notReady {}
        try await b.vault.transaction { $0.adopt(hearsay: "Casey", for: c.id) }
        do {
            try await offer(b, c, group)
            XCTFail("Someone else said that name")
        } catch Pairing.Failure.notReady {}
    }

    func testAnOfferNeedsTheGroup() async throws {
        let (a, b, c, group) = try await club()
        let roster = try await a.state().audience(for: group)
        try await offer(b, c, group)
        let asking = try await b.state()
        guard case .friendOffer(let offer) = asking.pendingEvents?.values.first?.kind else { return XCTFail("No offer") }
        try await a.service.remove(b.id, from: roster)
        // The first sync learns of the removal, the next one tidies up.
        for phone in [b, c, b] { try await phone.sync() }
        let left = try await b.state()
        XCTAssertTrue(FriendRequests(left).isEmpty, "It never went out")
        // The same offer from someone who isn't in that group any more.
        var state = try await c.state()
        let event = ChatEvent(deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                              sender: b.id, recipient: c.id, groupID: group, kind: .friendOffer(offer))
        XCTAssertTrue(try state.acceptEvent(event, from: b.id, delivery: event.deliveryID, expiry: event.expiresAt,
                                            now: now, ready: [group]))
        state.settleEvents(now: now, ready: [group], arriving: [])
        XCTAssertTrue(FriendRequests(state).isEmpty)
        XCTAssertEqual(state.heldEvents?.isEmpty, true)
    }

    /// The other phone ignores an offer from the future without a word. So the relay has to refuse it, and
    /// then the owner can ask again.
    func testAnOfferMadeByAWrongClockCanBeMadeAgain() async throws {
        let (_, b, c, group) = try await club()
        let start = Date(), ahead = start + 36_000
        await mail.setClock(start)
        for sealed in [false, true] {
            try await offer(b, c, group, at: ahead)
            if sealed {
                await mail.interceptSend { throw URLError(.timedOut) }
                do { try await b.sync(now: ahead); XCTFail("Lost connection") } catch URLError.timedOut {}
            }
            try await b.sync(now: start)
            try await c.sync(now: start)
            let asking = try await b.state(), asked = try await c.state()
            XCTAssertTrue(!FriendRequests(asked).incoming.isEmpty || FriendRequests(asking).asked.isEmpty,
                          "It waits for an answer to a question that nobody saw. Sealed: \(sealed)")
        }
        try await offer(b, c, group)
        for phone in [b, c] { try await phone.sync() }
        let asked = try await c.state()
        XCTAssertEqual(FriendRequests(asked).incoming.map(\.name), ["Blake"])
    }

    func testWhatAnOfferMaySay() async throws {
        let (_, b, c, group) = try await club()
        var state = try await c.state()
        let name = Username(name: "Blake", at: 5), time = now
        let mine = UUID()
        for bad in [FriendOffer(id: UUID(), issuedAt: .max, name: name), FriendOffer(id: UUID(), issuedAt: -1, name: name),
                    FriendOffer(id: UUID(), issuedAt: time + 600_000, name: name),
                    FriendOffer(id: UUID(), issuedAt: time - FriendLink.lifetime, name: name),
                    FriendOffer(id: UUID(), issuedAt: time, name: Username(name: "A\nB", at: 5))] {
            state.review(bad, from: b.id, in: group, now: time)
            XCTAssertTrue(FriendRequests(state).isEmpty)
        }
        // A second one replaces the first. The same one can't come back after a decision.
        state.review(FriendOffer(id: UUID(), issuedAt: time - 9, name: name), from: b.id, in: group, now: time)
        state.review(FriendOffer(id: mine, issuedAt: time - 8, name: name), from: b.id, in: group, now: time)
        XCTAssertEqual(state.pendingFriendRequests?.keys.map { $0 }, [mine])
        XCTAssertEqual(state.friendInvites?.count, 1)
        try state.decideFriendRequest(XCTUnwrap(state.friendInvites?.keys.first), approve: false, now: time)
        state.review(FriendOffer(id: mine, issuedAt: time - 8, name: name), from: b.id, in: group, now: time)
        XCTAssertTrue(FriendRequests(state).isEmpty)
    }
}
