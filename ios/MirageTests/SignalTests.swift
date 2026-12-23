import XCTest
import SignalKit

final class SignalTests: XCTestCase {
    func testExchangeAcrossRestart() throws {
        let aliceID = UUID(), bobID = UUID()
        let a = SignalEngine(id: aliceID, records: .init(), pins: [:])
        let b = SignalEngine(id: bobID, records: .init(), pins: [:])
        let aliceBundle = try a.bootstrap()
        let bobBundle = try b.bootstrap()
        let replenished = try b.bootstrap()
        XCTAssertEqual(replenished.identityKey, bobBundle.identityKey)
        XCTAssertNotEqual(replenished.oneTimeID, bobBundle.oneTimeID)
        XCTAssertNotEqual(replenished.kyber.key, bobBundle.kyber.key)
        XCTAssertNotEqual(aliceBundle.identityKey, bobBundle.identityKey)
        XCTAssertThrowsError(try a.establish(bobBundle))

        let alice = SignalEngine(id: aliceID, records: try a.records(), pins: [bobID: bobBundle.identityKey])
        let bobPins = [aliceID: aliceBundle.identityKey]
        var bob = SignalEngine(id: bobID, records: try b.records(), pins: bobPins)
        try alice.establish(bobBundle)
        let first = try alice.seal(Data("one".utf8), to: bobID)
        XCTAssertThrowsError(try b.open(first, from: aliceID))
        let wrongPin = SignalEngine(id: bobID, records: try b.records(), pins: [aliceID: bobBundle.identityKey])
        XCTAssertThrowsError(try wrongPin.open(first, from: aliceID))
        XCTAssertEqual(try bob.open(first, from: aliceID), Data("one".utf8))
        XCTAssertThrowsError(try bob.open(first, from: aliceID))

        let snapshot = try JSONEncoder().encode(bob.records())
        let restored = try JSONDecoder().decode(SignalRecords.self, from: snapshot)
        bob = SignalEngine(id: bobID, records: restored, pins: bobPins)
        let replyAfterRestart = try bob.seal(Data("two".utf8), to: aliceID)
        XCTAssertNotEqual(first.kind, replyAfterRestart.kind)
        XCTAssertEqual(try alice.open(replyAfterRestart, from: bobID), Data("two".utf8))
        let substitutedBundle = try SignalEngine(id: bobID, records: .init(), pins: [:]).bootstrap()
        XCTAssertThrowsError(try alice.establish(substitutedBundle))
    }

    func testOnlyAPacketThatCanNeverOpenIsUnreadable() throws {
        let aliceID = UUID(), bobID = UUID()
        let a = SignalEngine(id: aliceID, records: .init(), pins: [:])
        let b = SignalEngine(id: bobID, records: .init(), pins: [:])
        let pins = try [bobID: b.bootstrap()], known = try [aliceID: a.bootstrap().identityKey]
        let alice = SignalEngine(id: aliceID, records: try a.records(), pins: pins.mapValues(\.identityKey))
        let bob = SignalEngine(id: bobID, records: try b.records(), pins: known)
        try alice.establish(XCTUnwrap(pins[bobID]))
        let first = try alice.seal(Data("one".utf8), to: bobID), second = try alice.seal(Data("two".utf8), to: bobID)

        func isUnreadable(_ body: @autoclosure () throws -> Any?) -> Bool {
            do { _ = try body() } catch { return error is UnreadablePacket }
            XCTFail("Expected an error")
            return false
        }
        var bytes = first.bytes
        bytes[bytes.count - 1] ^= 1
        XCTAssertTrue(isUnreadable(try bob.open(Packet(kind: first.kind, bytes: bytes), from: aliceID)))
        for kind in [first.kind, 2] {
            XCTAssertTrue(isUnreadable(try bob.open(Packet(kind: kind, bytes: Data([1])), from: aliceID)))
        }
        XCTAssertTrue(isUnreadable(try SignalEngine.presentedKey(Packet(kind: first.kind, bytes: Data([1])))))
        XCTAssertEqual(try bob.open(first, from: aliceID), Data("one".utf8))
        XCTAssertTrue(isUnreadable(try bob.open(first, from: aliceID)), "Already open")

        // A suspension forgets the session, and the prekey it began with was used once.
        let reply = try bob.seal(Data("three".utf8), to: aliceID)
        var records = try bob.records(), sender = try alice.records()
        records.forgetSession(with: aliceID)
        sender.forgetSession(with: bobID)
        XCTAssertTrue(isUnreadable(try SignalEngine(id: bobID, records: records, pins: known).open(second, from: aliceID)))
        XCTAssertTrue(isUnreadable(try SignalEngine(id: aliceID, records: sender, pins: pins.mapValues(\.identityKey))
            .open(reply, from: bobID)))

        // These say nothing about the packet.
        XCTAssertFalse(isUnreadable(try SignalEngine(id: bobID, records: b.records(), pins: [:]).open(second, from: aliceID)))
        XCTAssertFalse(isUnreadable(try bob.open(Packet(kind: 9, bytes: second.bytes), from: aliceID)))
        XCTAssertEqual(try bob.open(second, from: aliceID), Data("two".utf8))
    }
}
