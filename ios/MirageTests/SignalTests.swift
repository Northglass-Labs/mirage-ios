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
}
