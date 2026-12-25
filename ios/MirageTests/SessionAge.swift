import Foundation
import SignalKit
import XCTest
@testable import Mirage

/// For tests that aren't about how old a session is. The app always says what time it is.
private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

extension SignalEngine {
    func establish(_ peer: PublicBundle) throws { try establish(peer, now: now) }
    func seal(_ bytes: Data, to peer: UUID) throws -> Packet { try seal(bytes, to: peer, now: now) }
}

extension LocalState {
    func strangers(in ready: Set<UUID>) -> [Card] { strangers(in: ready, now: now) }
    func storyAccess(for contact: Contact) -> StoryAccess? { storyAccess(for: contact, now: now) }
    func audience(for id: UUID) throws -> GroupAudience { try audience(for: id, now: now) }
    func timerAudience(for id: UUID) throws -> (audience: GroupAudience, expectedPolicy: PolicyStamp) {
        try timerAudience(for: id, now: now)
    }
    mutating func prepareTimerReset(_ duration: ChatDuration, expected: GroupAudience, stamp: PolicyStamp,
                                    messageID: UUID, expiresAt: Int64) throws -> TimerChange {
        try prepareTimerReset(duration, expected: expected, stamp: stamp, messageID: messageID, expiresAt: expiresAt, now: now)
    }
}

extension Vault {
    /// As if this phone had first written to the other one that long ago. Without `answered`, nothing came back.
    func startSession(with other: Vault, _ age: TimeInterval, answered: Bool = false) async throws {
        let start = now - Int64(age * 1000)
        let me = try inspect { state, _ in try state.enrolled().card }
        let (peer, bundle) = try await other.transaction { state in
            let card = try state.enrolled().card
            let engine = SignalEngine(id: card.id, records: state.records, pins: [:])
            let bundle = try engine.bootstrap()
            state.records = try engine.records()
            return (card, bundle)
        }
        let first = try transaction { state in
            state.records.forgetSession(with: peer.id)
            let engine = SignalEngine(id: me.id, records: state.records, pins: [peer.id: peer.identityKey])
            try engine.establish(bundle, now: start)
            let packet = try engine.seal(Data([1]), to: peer.id, now: start)
            state.records = try engine.records()
            return packet
        }
        guard answered else { return }
        let answer = try await other.transaction { state in
            let engine = SignalEngine(id: peer.id, records: state.records, pins: [me.id: me.identityKey])
            _ = try engine.open(first, from: me.id)
            state.observe(me) // A phone has no session with someone it doesn't know.
            let packet = try engine.seal(Data([2]), to: me.id, now: start)
            state.records = try engine.records()
            return packet
        }
        try transaction { state in
            let engine = SignalEngine(id: me.id, records: state.records, pins: [peer.id: peer.identityKey])
            _ = try engine.open(answer, from: peer.id)
            state.records = try engine.records()
        }
    }
}

extension Vault {
    /// As if both had first written at the same moment, that long ago, and nobody had since. Both can write for 30 days.
    /// Then the one whose session won still waits for its first answer.
    func crossSessions(with other: Vault, _ age: TimeInterval) async throws {
        let start = now - Int64(age * 1000)
        func change<T: Sendable>(_ vault: Vault, _ peer: Card, _ body: @Sendable @escaping (SignalEngine) throws -> T) async throws -> T {
            try await vault.transaction { state in
                let engine = SignalEngine(id: try state.enrolled().card.id, records: state.records, pins: [peer.id: peer.identityKey])
                let result = try body(engine)
                state.records = try engine.records()
                return result
            }
        }
        let cards = try await [self, other].asyncMap { vault in try await vault.inspect { state, _ in try state.enrolled().card } }
        let sides = [(vault: self, me: cards[0], peer: cards[1]), (vault: other, me: cards[1], peer: cards[0])]
        var bundles: [PublicBundle] = [], firsts: [Packet] = []
        for side in sides {
            try await side.vault.transaction { $0.records.forgetSession(with: side.peer.id) }
            bundles.append(try await change(side.vault, side.peer) { try $0.bootstrap() })
        }
        for (side, bundle) in zip(sides, bundles.reversed()) {
            firsts.append(try await change(side.vault, side.peer) { engine in
                try engine.establish(bundle, now: start)
                return try engine.seal(Data([1]), to: side.peer.id, now: start)
            })
        }
        for (side, first) in zip(sides, firsts.reversed()) {
            _ = try await change(side.vault, side.peer) { try $0.open(first, from: side.peer.id) }
        }
    }

    /// This phone wrote to them too long ago and got no answer. Now their request is here, but the ID of its session is
    /// the lower one, so libsignal keeps the old session as the current one. That happens about half the time.
    func receive(_ request: FriendDelivery, from other: Vault) async throws {
        let before = try inspect { state, _ in state }, sender = request.owner.id
        repeat {
            try transaction { $0 = before }
            try await startSession(with: other, tooLongUnanswered)
            try transaction { state in
                XCTAssertTrue(try state.receiveFriendControl(request.packet, from: sender, delivery: request.deliveryID,
                                                             expiry: request.expiresAt, now: now))
            }
        } while try inspect { state, _ in state.records.canSeal(for: sender, now: now) }
    }
}

extension SignalRecords {
    /// As if this phone could no longer read any of its sessions, or any that a claim has replaced.
    func damaged(replaced: Bool = false) throws -> SignalRecords {
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any])
        let key = replaced ? "setAside" : "sessions", wrong = Data([255, 255]).base64EncodedString()
        // Each person's ID is followed by the session with them, or by a list of those.
        let sessions = try XCTUnwrap(fields[key] as? [Any])
        XCTAssertFalse(sessions.isEmpty)
        fields[key] = sessions.map { item -> Any in
            if let list = item as? [String] { return list.map { _ in wrong } }
            return (item as? String).flatMap(UUID.init) == nil ? wrong : item
        }
        return try JSONDecoder().decode(SignalRecords.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        for element in self { result.append(try await transform(element)) }
        return result
    }
}

/// As long as Signal goes on without an answer, and a second more.
let tooLongUnanswered: TimeInterval = 30 * 86_400 + 1
