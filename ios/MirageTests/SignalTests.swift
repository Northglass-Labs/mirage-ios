import XCTest
@testable import SignalKit

final class SignalTests: XCTestCase {
    /// What `SignalRecords` saves. The package keeps its fields to itself.
    private struct Saved: Codable {
        var identity: Data?
        var registrationID: UInt32?
        var nextID: UInt32
        var signed: [UInt32: Data], oneTime: [UInt32: Data], kyber: [UInt32: Data]
        var sessions: [UUID: Data]
        struct LastResort: Codable {
            let made: Int64
            var unanswered: PublicBundle?
            var isOffered: Bool
            var replaced: Int64?
            var accepted: Set<Data>
        }
        var lastResort: [UInt32: LastResort]?
        var lastResortRefused: Int64?
        var setAside: [UUID: [Data]]?

        /// How many of a bundle's three keys are left.
        func keys(_ id: UInt32) -> Int { [signed, oneTime, kyber].count { $0[id] != nil } }

        init(_ records: SignalRecords) throws {
            self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(records))
        }

        func records() throws -> SignalRecords {
            try JSONDecoder().decode(SignalRecords.self, from: JSONEncoder().encode(self))
        }
    }

    func testASignedPrekeyGoesOnceItsBundleIsUsed() throws {
        let aliceID = UUID(), bobID = UUID(), carolID = UUID()
        func engine(_ id: UUID) -> SignalEngine { SignalEngine(id: id, records: .init(), pins: [:]) }
        let a = engine(aliceID), b = engine(bobID), c = engine(carolID)
        let claimed = try b.bootstrap(), waiting = try b.bootstrap()
        let known = try [aliceID: a.bootstrap().identityKey, carolID: c.bootstrap().identityKey]
        let pins = [bobID: claimed.identityKey]
        let alice = SignalEngine(id: aliceID, records: try a.records(), pins: pins)
        try alice.establish(claimed)
        let packets = try ["one", "two", "three", "four"].map { try alice.seal(Data($0.utf8), to: bobID) }
        XCTAssertEqual(Set(packets.map(\.kind)), [3], "Each names the bundle until Bob answers")

        let before = try b.records()
        XCTAssertEqual(try Set(Saved(before).signed.keys), [claimed.signed.id, waiting.signed.id])
        var bob = SignalEngine(id: bobID, records: before, pins: known)
        XCTAssertEqual(try bob.open(packets[1], from: aliceID), Data("two".utf8))
        let after = try Saved(bob.records())
        XCTAssertEqual(Set(after.signed.keys), [waiting.signed.id])
        XCTAssertEqual(Set(after.oneTime.keys), [waiting.oneTimeID])
        XCTAssertEqual(Set(after.kyber.keys), [waiting.kyber.id])

        // The session has what the rest of the messages need, in any order and after a restart.
        bob = SignalEngine(id: bobID, records: try after.records(), pins: known)
        XCTAssertEqual(try bob.open(packets[0], from: aliceID), Data("one".utf8))
        XCTAssertThrowsError(try bob.open(packets[0], from: aliceID)) { XCTAssertTrue($0 is UnreadablePacket) }
        XCTAssertEqual(try bob.open(packets[2], from: aliceID), Data("three".utf8))
        let reply = try bob.seal(Data("five".utf8), to: aliceID)
        XCTAssertEqual(try alice.open(reply, from: bobID), Data("five".utf8))
        XCTAssertEqual(try bob.open(alice.seal(Data("six".utf8), to: bobID), from: aliceID), Data("six".utf8))
        XCTAssertEqual(try bob.open(packets[3], from: aliceID), Data("four".utf8))

        // A message that was opened but never saved opens again.
        XCTAssertEqual(try SignalEngine(id: bobID, records: before, pins: known).open(packets[1], from: aliceID), Data("two".utf8))

        // The other bundle still opens the message of whoever claims it.
        let carol = SignalEngine(id: carolID, records: try c.records(), pins: pins)
        try carol.establish(waiting)
        XCTAssertEqual(try bob.open(carol.seal(Data("Hi".utf8), to: bobID), from: carolID), Data("Hi".utf8))
        XCTAssertTrue(try Saved(bob.records()).signed.isEmpty)
    }

    func testSignedPrekeysLeftFromBeforeGoAtTheNextSave() throws {
        let engine = SignalEngine(id: UUID(), records: .init(), pins: [:])
        let ids = try (0..<4).map { _ in try engine.bootstrap().signed.id }
        var saved = try Saved(engine.records())
        saved.oneTime[ids[0]] = nil
        saved.kyber[ids[0]] = nil
        saved.oneTime[ids[1]] = nil
        saved.kyber[ids[2]] = nil
        let next = try Saved(SignalEngine(id: UUID(), records: saved.records(), pins: [:]).records())
        XCTAssertEqual(next.signed, saved.signed.filter { $0.key != ids[0] })
        XCTAssertEqual(next.oneTime, saved.oneTime)
        XCTAssertEqual(next.kyber, saved.kyber)
        XCTAssertEqual(next.identity, saved.identity)
    }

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

    // MARK: The age of a session

    func testCanSealSaysWhatSealingDoes() throws {
        let alice = UUID(), bob = UUID(), second: Int64 = 1000, day = 86_400 * second, start = 20_000 * day
        let a = SignalEngine(id: alice, records: .init(), pins: [:]), b = SignalEngine(id: bob, records: .init(), pins: [:])
        let aPins = try [bob: b.bootstrap()], bPins = try [alice: a.bootstrap().identityKey]
        let pins = aPins.mapValues(\.identityKey)
        func check(_ records: SignalRecords, for peer: UUID, as id: UUID, at now: Int64, _ expected: Bool,
                   _ message: String, line: UInt = #line) {
            let engine = SignalEngine(id: id, records: records, pins: id == alice ? pins : bPins)
            XCTAssertEqual(records.canSeal(for: peer, now: now), expected, message, line: line)
            XCTAssertEqual((try? engine.seal(Data([1]), to: peer, now: now)) != nil, expected, message, line: line)
        }
        let fresh = try a.records()
        check(fresh, for: bob, as: alice, at: start, false, "There is no session")

        var phone = SignalEngine(id: alice, records: fresh, pins: pins)
        try phone.establish(XCTUnwrap(aPins[bob]), now: start)
        let hello = try phone.seal(Data("Hello".utf8), to: bob, now: start), unanswered = try phone.records()
        for (age, expected) in [(0, true), (29 * day, true), (30 * day, true), (30 * day + second, false), (400 * day, false)] {
            check(unanswered, for: bob, as: alice, at: start + age, expected, "Unanswered for \(age / second) s")
        }
        check(unanswered, for: bob, as: alice, at: start - 60 * day, true, "The clock was ahead")

        // Whoever received the first message has had an answer, so to speak.
        let other = SignalEngine(id: bob, records: try b.records(), pins: bPins)
        _ = try other.open(hello, from: alice)
        let received = try other.records()
        let answer = try other.seal(Data("Hi".utf8), to: alice, now: start)
        phone = SignalEngine(id: alice, records: unanswered, pins: pins)
        _ = try phone.open(answer, from: bob)
        let answered = try phone.records()
        for days in [Int64(0), 29, 31, 60, 4000] {
            check(received, for: alice, as: bob, at: start + days * day, true, "Received \(days) days ago")
            check(answered, for: bob, as: alice, at: start + days * day, true, "Answered, \(days) days old")
        }
        // An answer counts whenever it comes.
        phone = SignalEngine(id: alice, records: unanswered, pins: pins)
        _ = try phone.open(answer, from: bob)
        XCTAssertNoThrow(try phone.seal(Data([1]), to: bob, now: start + 60 * day))

        // A new session starts the 30 days again, whatever became of the one before it.
        for old in [unanswered, answered] {
            phone = SignalEngine(id: alice, records: old, pins: pins)
            try phone.establish(b.bootstrap(), now: start + 40 * day)
            let replaced = try phone.records()
            for (days, expected) in [(Int64(40), true), (70, true), (71, false)] {
                check(replaced, for: bob, as: alice, at: start + days * day, expected, "Replaced, on day \(days)")
            }
        }
    }

    /// libsignal closes a session on which it only ever sends, while they write on another one.
    func testCanSealSaysNoOnceSignalHasClosedTheSession() throws {
        let (alice, bob) = try stuck()
        XCTAssertTrue(alice.canWrite(to: bob, at: 0))
        for n in 1...3 {
            _ = try alice.write("Never arrives \(n)", to: bob, at: 0)
            XCTAssertEqual(try alice.read(bob.write("On his own \(n)", to: alice, at: 0), from: bob), "On his own \(n)")
        }
        XCTAssertFalse(alice.canWrite(to: bob, at: 0), "There is no current session")
        XCTAssertThrowsError(try alice.write("No", to: bob, at: 0))
        try alice.claim(from: bob, at: 0)
        XCTAssertEqual(try bob.read(alice.write("Yes", to: bob, at: 0), from: alice), "Yes")
        XCTAssertEqual(try alice.read(bob.write("Good", to: alice, at: 0), from: bob), "Good")
    }

    func testWhatTheySentOnAnAbandonedSessionStillOpens() throws {
        let alice = UUID(), bob = UUID(), day: Int64 = 86_400_000, start = 20_000 * day, later = start + 31 * day
        let a = SignalEngine(id: alice, records: .init(), pins: [:]), b = SignalEngine(id: bob, records: .init(), pins: [:])
        let bundles = try [b.bootstrap(), b.bootstrap()]
        let other = SignalEngine(id: bob, records: try b.records(), pins: [alice: try a.bootstrap().identityKey])
        let phone = SignalEngine(id: alice, records: try a.records(), pins: [bob: bundles[0].identityKey])
        func text(_ packet: Packet, to engine: SignalEngine, from peer: UUID) throws -> String {
            String(decoding: try engine.open(packet, from: peer), as: UTF8.self)
        }
        try phone.establish(bundles[0], now: start)
        let first = try phone.seal(Data("One".utf8), to: bob, now: start)
        XCTAssertEqual(try text(first, to: other, from: alice), "One")
        let late = try ["Two", "Three"].map { try other.seal(Data($0.utf8), to: alice, now: later) }

        XCTAssertThrowsError(try phone.seal(Data("Four".utf8), to: bob, now: later))
        try phone.establish(bundles[1], now: later)
        let next = try phone.seal(Data("Four".utf8), to: bob, now: later)
        XCTAssertEqual(try text(late[0], to: phone, from: bob), "Two")
        XCTAssertEqual(try text(next, to: other, from: alice), "Four")
        XCTAssertEqual(try text(late[1], to: phone, from: bob), "Three")
        let last = try (other.seal(Data("Five".utf8), to: alice, now: later), phone.seal(Data("Six".utf8), to: bob, now: later))
        XCTAssertEqual(try text(last.0, to: phone, from: bob), "Five")
        XCTAssertEqual(try text(last.1, to: other, from: alice), "Six")
    }

    // MARK: Sessions that a claim replaces

    /// One phone of two. Whatever it does is saved and read again, as its vault does it.
    private final class Phone {
        let id = UUID()
        var records = SignalRecords()
        private var pins: [UUID: Data] = [:]
        var engine: SignalEngine { SignalEngine(id: id, records: records, pins: pins) }

        func meet(_ peer: Phone) throws { pins[peer.id] = try peer.act { try $0.bootstrap() }.identityKey }

        func act<T>(_ body: (SignalEngine) throws -> T) throws -> T {
            let engine = engine, result = try body(engine), done = try engine.records()
            records = try PropertyListDecoder().decode(SignalRecords.self, from: PropertyListEncoder().encode(done))
            XCTAssertEqual(records, done)
            return result
        }

        func lastResort(at now: Int64) throws -> PublicBundle {
            let bundle = try act { try XCTUnwrap($0.lastResort(now: now)) }
            records.settleLastResort(bundle, taken: true, now: now)
            return bundle
        }

        func claim(from peer: Phone, at now: Int64) throws { try start(with: peer.act { try $0.bootstrap() }, at: now) }
        func start(with bundle: PublicBundle, at now: Int64) throws { try act { try $0.establish(bundle, now: now) } }
        func canWrite(to peer: Phone, at now: Int64) -> Bool { records.canSeal(for: peer.id, now: now) }
        func write(_ text: String, to peer: Phone, at now: Int64) throws -> Packet {
            try act { try $0.seal(Data(text.utf8), to: peer.id, now: now) }
        }
        func read(_ packet: Packet, from peer: Phone) throws -> String {
            try String(decoding: act { try $0.open(packet, from: peer.id) }, as: UTF8.self)
        }

        /// Nothing opens it, and trying leaves no trace.
        func refuse(_ packet: Packet, from peer: Phone, _ message: String = "", line: UInt = #line) throws {
            let engine = engine
            XCTAssertThrowsError(try engine.open(packet, from: peer.id), message, line: line) {
                XCTAssertTrue($0 is UnreadablePacket, "\(message): \($0)", line: line)
            }
            XCTAssertEqual(try engine.records(), records, message, line: line)
        }

        func setAside(for peer: Phone) throws -> [Data] { try Saved(records).setAside?[peer.id] ?? [] }

        /// Something that arrives after `lost` others that never do. Whoever opens it keeps the keys of those, up to 2000.
        func write(_ text: String, to peer: Phone, after lost: Int) throws -> Packet {
            try act { engine in
                for _ in 0..<lost { _ = try engine.seal(Data([1]), to: peer.id, now: 0) }
                return try engine.seal(Data(text.utf8), to: peer.id, now: 0)
            }
        }
    }

    private func phones() throws -> (Phone, Phone) {
        let alice = Phone(), bob = Phone()
        try alice.meet(bob)
        try bob.meet(alice)
        return (alice, bob)
    }

    /// Alice has read Bob's first message, but stays on her own session, as its ID is higher. Bob never heard of it.
    private func stuck() throws -> (Phone, Phone) {
        while true {
            let (alice, bob) = try phones()
            try alice.claim(from: bob, at: 0)
            try bob.claim(from: alice, at: 0)
            _ = try alice.read(bob.write("Hello", to: alice, at: 0), from: bob)
            if !alice.canWrite(to: bob, at: 31 * Self.day) { return (alice, bob) }
        }
    }

    func testWhatTheyWriteOnTheFirstSessionOpensAfterAnyNumberOfClaims() throws {
        for claims in [4, 13, 36] {
            let (alice, bob) = try phones()
            try alice.claim(from: bob, at: 0)
            XCTAssertEqual(try bob.read(alice.write("Hello", to: bob, at: 0), from: alice), "Hello")
            for n in 1...claims { try alice.claim(from: bob, at: Int64(n) * 31 * Self.day) }
            XCTAssertEqual(try alice.setAside(for: bob).count, claims)

            let now = Int64(claims) * 31 * Self.day, sealed = try bob.write("Still here", to: alice, at: now)
            let engine = alice.engine
            XCTAssertEqual(try engine.open(sealed, from: bob.id), Data("Still here".utf8), "\(claims)")
            XCTAssertThrowsError(try engine.open(sealed, from: bob.id), "Before it is saved")
            XCTAssertEqual(try alice.read(sealed, from: bob), "Still here")
            try alice.refuse(sealed, from: bob, "A second time")
            XCTAssertEqual(try alice.read(bob.write("And here", to: alice, at: now), from: bob), "And here")
            XCTAssertEqual(try bob.read(alice.write("So am I", to: bob, at: now), from: alice), "So am I")
        }
    }

    // MARK: Which replaced session is tried

    /// `open` looks for these keys in a record's bytes. If a later libsignal stores them in another way, change that.
    func testARecordHoldsTheKeysOfWhatItHasOpened() throws {
        func open(_ packet: Packet, on alice: Phone, from bob: Phone, isKnown: Bool = false, _ message: String) throws {
            let key = try packet.sessionKey().key
            func holds() throws -> Bool { try XCTUnwrap(Saved(alice.records).sessions[bob.id]).range(of: key) != nil }
            XCTAssertEqual(key.count, 33)
            XCTAssertEqual(try holds(), isKnown, message)
            _ = try alice.read(packet, from: bob)
            XCTAssertTrue(try holds(), message)
        }
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        try open(bob.write("Hi", to: alice, at: 0), on: alice, from: bob, "An ordinary message")
        _ = try bob.read(alice.write("How are you?", to: bob, at: 0), from: alice)
        let late = try bob.write("Fine", to: alice, at: 0)
        XCTAssertNotNil(try late.sessionKey().counter)

        try bob.claim(from: alice, at: 0)
        let first = try bob.write("Again", to: alice, at: 0)
        XCTAssertNil(try first.sessionKey().counter)
        try open(first, on: alice, from: bob, "A first message")
        try open(late, on: alice, from: bob, "An ordinary message, on an archived session")

        var isArchived = false
        // Until Bob's session has the lower ID, and is archived at once. That is every second time.
        for _ in 1...100 where !isArchived {
            let (alice, bob) = try phones()
            try alice.claim(from: bob, at: 0)
            try bob.claim(from: alice, at: 0)
            let first = try bob.write("Hello", to: alice, at: 0), before = alice.records
            _ = try alice.read(first, from: bob)
            guard !alice.canWrite(to: bob, at: 31 * Self.day) else { continue }
            alice.records = before
            try open(first, on: alice, from: bob, "A first message, on an archived session")
            isArchived = true
        }
        XCTAssertTrue(isArchived, "libsignal no longer archives such a session")
    }

    /// Alice began the session and read no answer for a month, while Bob wrote a lot. She claims before she reads.
    func testABusyMonthAwayCostsNoMessage() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        let packet = try bob.write("You missed a lot", to: alice, after: 2600)
        XCTAssertEqual(try packet.sessionKey().counter, 2600)
        try alice.claim(from: bob, at: 31 * Self.day)
        XCTAssertEqual(try alice.read(packet, from: bob), "You missed a lot")
    }

    /// Bob goes on writing on the first session and Alice never answers. His counter there only grows, and the session
    /// goes one place down with each claim.
    func testAReplacedSessionStaysOpenHoweverLongTheyWriteOnIt() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        for month in 1...12 {
            try alice.claim(from: bob, at: Int64(month) * 31 * Self.day)
            let packet = try bob.write("\(month)", to: alice, after: 700)
            XCTAssertEqual(try alice.read(packet, from: bob), "\(month)")
            if month == 12 { XCTAssertGreaterThan(try XCTUnwrap(packet.sessionKey().counter) * month, 72_000) }
        }
    }

    /// Bob's chain is new to all of Alice's sessions. The further down his is, the fewer messages may have come before.
    /// libsignal itself opens none that more than 24,999 others came before, on the current session (place 0) either.
    func testHowFarAMessageOnANewChainMayBeAhead() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        let counters = [2000, 2001, 24_000, 24_001, 24_999, 25_000]
        let packets = try bob.act { engine in
            try (0...25_000).reduce(into: [Int: Packet]()) { packets, n in
                let packet = try engine.seal(Data("\(n)".utf8), to: alice.id, now: 0)
                if counters.contains(n) { packets[n] = packet }
            }
        }
        var places = [0: alice.records]
        for place in 1...36 {
            try alice.claim(from: bob, at: 0)
            places[place] = alice.records
        }
        for (place, counter, opens) in [(0, 24_999, true), (0, 25_000, false), (2, 24_999, true), (3, 24_000, true), (3, 24_001, false),
                                        (36, 2000, true), (36, 2001, false)] {
            alice.records = try XCTUnwrap(places[place])
            let packet = try XCTUnwrap(packets[counter])
            XCTAssertEqual(try packet.sessionKey().counter, counter)
            if opens { XCTAssertEqual(try? alice.read(packet, from: bob), "\(counter)", "Place \(place)") }
            else { try alice.refuse(packet, from: bob, "\(counter) at place \(place)") }
        }
    }

    /// Bob's app is changed, and he has made a session with the same base key for each record. Trying them all would cost
    /// Alice's phone as much as he likes, so only the newest is tried. Copies of one record show which one was.
    func testAFirstMessageIsTriedOnOneReplacedSessionOnly() throws {
        let (alice, bob) = try phones()
        try bob.claim(from: alice, at: 0)
        _ = try alice.read(bob.write("Hello", to: alice, at: 0), from: bob)
        let packet = try bob.write("Again", to: alice, at: 0)
        XCTAssertNil(try packet.sessionKey().counter)
        try alice.claim(from: bob, at: 0)
        var saved = try Saved(alice.records)
        let copy = try XCTUnwrap(saved.setAside?[bob.id]?.first)
        saved.setAside?[bob.id] = Array(repeating: copy, count: 36)
        alice.records = try saved.records()
        XCTAssertEqual(try alice.read(packet, from: bob), "Again")
        let after = try alice.setAside(for: bob)
        XCTAssertNotEqual(after[0], copy)
        XCTAssertEqual(Array(after.dropFirst()), Array(repeating: copy, count: 35))
        try alice.refuse(packet, from: bob, "Any of the other 35 would open it")
    }

    /// As above, with a key that one of the records knows. `new` could open the message as well, as a chain it has yet to
    /// see.
    func testAMessageOnAKnownChainIsTriedOnOneReplacedSessionOnly() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        try alice.claim(from: bob, at: 0)
        let new = try XCTUnwrap(alice.setAside(for: bob).first)
        _ = try alice.read(bob.write("One", to: alice, at: 0), from: bob)
        let known = try XCTUnwrap(alice.setAside(for: bob).first)
        let packet = try bob.write("Two", to: alice, at: 0)
        var saved = try Saved(alice.records)
        saved.setAside?[bob.id] = [new, new, known, known, new]
        alice.records = try saved.records()
        XCTAssertEqual(try alice.read(packet, from: bob), "Two")
        let after = try alice.setAside(for: bob)
        XCTAssertNotEqual(after[2], known)
        XCTAssertEqual([after[0], after[1], after[3], after[4]], [new, new, known, new])
        try alice.refuse(packet, from: bob, "Any of the other four would open it")
    }

    /// It may be the one that the message belongs to, so the message has to wait.
    func testAReplacedSessionThatCannotBeReadCountsEvenIfItIsNotTried() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        try alice.claim(from: bob, at: 0)
        let known = try bob.write("One", to: alice, at: 0), next = try bob.write("Two", to: alice, at: 0)
        _ = try alice.read(known, from: bob)
        for _ in 1...3 { try alice.claim(from: bob, at: 0) }
        let far = try bob.write("Far", to: alice, after: 3)
        var saved = try Saved(alice.records)
        saved.setAside?[bob.id]?[1] = Data([255])
        alice.records = try saved.records()

        // A first message for keys that are gone, and one that was read before.
        let spent = try alice.act { try $0.bootstrap() }
        saved = try Saved(alice.records)
        saved.kyber[spent.oneTimeID] = nil
        alice.records = try saved.records()
        let kept = bob.records
        try bob.start(with: spent, at: 0)
        let first = try bob.write("Too late", to: alice, at: 0)
        bob.records = kept
        for (name, packet) in [("first", first), ("known", known)] {
            let engine = alice.engine
            XCTAssertThrowsError(try engine.open(packet, from: bob.id), name) { XCTAssertFalse($0 is UnreadablePacket, "\(name): \($0)") }
            XCTAssertEqual(try engine.records(), alice.records, name)
        }
        for (packet, text) in [(next, "Two"), (far, "Far")] { XCTAssertEqual(try alice.read(packet, from: bob), text) }
    }

    // MARK: The version of a message

    /// Changes the version that a session record has for its newest session. It is the first thing in there.
    private func setVersion(_ version: UInt8, in record: Data) throws -> Data {
        let place = try XCTUnwrap(record.range(of: Data([0x08, 0x04])))
        XCTAssertLessThan(place.lowerBound, 5)
        var record = record
        record[place.lowerBound + 1] = version
        return record
    }

    /// Changes the version of the message inside a first message. After it comes that message's first field, a key.
    private func setVersion(_ version: UInt8, in first: Packet) throws -> Packet {
        var bytes = first.bytes
        bytes[try XCTUnwrap(bytes.range(of: Data([0x44, 0x0A, 33, 5]))).lowerBound] = version << 4 | 4
        let packet = Packet(kind: first.kind, bytes: bytes)
        XCTAssertEqual(try packet.version(), UInt32(version))
        return packet
    }

    /// `isUnreadable` counts on that number. If this fails with a later libsignal, change it there.
    func testEverySessionHasVersion4() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        let first = try alice.write("Hello", to: bob, at: 0)
        XCTAssertEqual(try first.version(), 4, "The one who began it")
        _ = try bob.read(first, from: alice)
        XCTAssertEqual(try bob.write("Hi", to: alice, at: 0).version(), 4, "The other one")
    }

    /// Bob goes on sending first messages, on the session that Alice has now or on one that a claim has replaced.
    private func firstMessages(replaced: Bool) throws -> (alice: Phone, bob: Phone, packet: Packet) {
        let (alice, bob) = try phones()
        try bob.claim(from: alice, at: 0)
        _ = try alice.read(bob.write("Hello", to: alice, at: 0), from: bob)
        let packet = try bob.write("Again", to: alice, at: 0)
        XCTAssertNil(try packet.sessionKey().counter)
        if replaced { try alice.claim(from: bob, at: 0) }
        XCTAssertEqual(try alice.setAside(for: bob).count, replaced ? 1 : 0)
        return (alice, bob, packet)
    }

    func testAFirstMessageOfAnotherVersionIsUnreadableOnTheCurrentSession() throws {
        let (alice, bob, packet) = try firstMessages(replaced: false)
        try alice.refuse(setVersion(3, in: packet), from: bob)
        XCTAssertEqual(try alice.read(packet, from: bob), "Again")
    }

    func testAFirstMessageOfAnotherVersionIsUnreadableOnAReplacedSession() throws {
        let (alice, bob, packet) = try firstMessages(replaced: true)
        try alice.refuse(setVersion(3, in: packet), from: bob)
        XCTAssertEqual(try alice.read(packet, from: bob), "Again")
    }

    /// Nothing is wrong with the message then, so it has to wait.
    private func assertWaits(_ packet: Packet, on alice: Phone, from bob: Phone, line: UInt = #line) throws {
        let engine = alice.engine
        XCTAssertThrowsError(try engine.open(packet, from: bob.id), line: line) {
            XCTAssertFalse($0 is UnreadablePacket, "\($0)", line: line)
        }
        XCTAssertEqual(try engine.records(), alice.records, line: line)
    }

    func testAFirstMessageWaitsIfTheCurrentSessionHasAWrongVersion() throws {
        let (alice, bob, packet) = try firstMessages(replaced: false), intact = alice.records
        var saved = try Saved(intact)
        saved.sessions[bob.id] = try setVersion(3, in: XCTUnwrap(saved.sessions[bob.id]))
        alice.records = try saved.records()
        try assertWaits(packet, on: alice, from: bob)
        alice.records = intact
        XCTAssertEqual(try alice.read(packet, from: bob), "Again")
    }

    func testAFirstMessageWaitsIfTheReplacedSessionHasAWrongVersion() throws {
        let (alice, bob, packet) = try firstMessages(replaced: true), intact = alice.records
        var saved = try Saved(intact)
        saved.setAside?[bob.id] = [try setVersion(3, in: XCTUnwrap(alice.setAside(for: bob).first))]
        alice.records = try saved.records()
        try assertWaits(packet, on: alice, from: bob)
        alice.records = intact
        XCTAssertEqual(try alice.read(packet, from: bob), "Again")
    }

    // MARK: How much is kept for one person

    func testTheThirtySeventhClaimForgetsTheFirstSession() throws {
        let (alice, bob) = try phones(), now = 37 * 31 * Self.day
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        for n in 1...37 { try alice.claim(from: bob, at: Int64(n) * 31 * Self.day) }
        XCTAssertEqual(try alice.setAside(for: bob).count, 36)
        try alice.refuse(bob.write("After three years", to: alice, at: now), from: bob)
        XCTAssertEqual(try bob.read(alice.write("Are you there?", to: bob, at: now), from: alice), "Are you there?")
        XCTAssertEqual(try alice.read(bob.write("Yes", to: alice, at: now), from: bob), "Yes")
    }

    /// Bob's app is changed. He never answers Alice's sessions and begins his own with IDs below theirs, so libsignal
    /// closes hers after three exchanges and she has to claim again. One last-resort bundle of hers is enough for all.
    func testSomeoneWhoKeepsMakingAliceClaimFillsOnlySoMuch() throws {
        let (alice, bob) = try phones(), bundle = try alice.lastResort(at: 0)
        try alice.claim(from: bob, at: 0)
        var late: [Packet] = []
        for n in 1...40 {
            let before = alice.records
            repeat {
                alice.records = before
                try bob.start(with: bundle, at: 0)
                _ = try alice.read(bob.write("Hello", to: alice, at: 0), from: bob)
            } while alice.canWrite(to: bob, at: 31 * Self.day)
            for _ in 1...3 {
                _ = try alice.write("Never read", to: bob, at: 0)
                _ = try alice.read(bob.write("On his own", to: alice, at: 0), from: bob)
            }
            late.append(try bob.write("\(n)", to: alice, at: 0))
            XCTAssertFalse(alice.canWrite(to: bob, at: 0))
            try alice.claim(from: bob, at: 0)
            let kept = try alice.setAside(for: bob)
            XCTAssertEqual(kept.count, min(n, 36))
            XCTAssertLessThanOrEqual(kept.map(\.count).reduce(0, +), 1_048_576)
        }
        XCTAssertEqual(try Saved(alice.records).keys(bundle.oneTimeID), 3, "Nothing may build the forgotten ones again")
        for (index, packet) in late.enumerated() {
            if index < 4 { try alice.refuse(packet, from: bob, "\(index + 1)") }
            else { XCTAssertEqual(try alice.read(packet, from: bob), "\(index + 1)") }
        }
    }

    func testLargeSessionsAreForgottenSooner() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        var late: [Packet] = [], sizes: [Int] = []
        for n in 1...8 {
            _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
            _ = try alice.read(bob.write("At last", to: alice, after: 2000), from: bob)
            late.append(try bob.write("\(n)", to: alice, at: 0))
            try alice.claim(from: bob, at: 0)
            let kept = try alice.setAside(for: bob).map(\.count)
            sizes.insert(try XCTUnwrap(kept.first), at: 0)
            var total = 0
            XCTAssertEqual(kept, Array(sizes.prefix { total += $0; return total <= 1_048_576 }), "No more goes than has to")
        }
        let forgotten = try 8 - alice.setAside(for: bob).count
        XCTAssertGreaterThan(forgotten, 0)
        for (index, packet) in late.enumerated() {
            if index < forgotten { try alice.refuse(packet, from: bob, "\(index + 1)") }
            else { XCTAssertEqual(try alice.read(packet, from: bob), "\(index + 1)") }
        }
    }

    /// The keys of what he skips go into a session that Alice set aside long ago, so it can grow without another claim.
    func testASessionThatIsSetAsideCannotGrowWithoutEnd() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        var bobs: [SignalRecords] = []
        for _ in 1...8 {
            _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
            bobs.append(bob.records)
            try alice.claim(from: bob, at: 0)
        }
        XCTAssertEqual(try alice.setAside(for: bob).count, 8)
        for (index, records) in bobs.enumerated() {
            bob.records = records
            XCTAssertEqual(try alice.read(bob.write("At last", to: alice, after: 2000), from: bob), "At last")
            XCTAssertLessThanOrEqual(try alice.setAside(for: bob).map(\.count).reduce(0, +), 1_048_576, "\(index)")
            bobs[index] = bob.records
        }
        XCTAssertLessThan(try alice.setAside(for: bob).count, 8)
        bob.records = bobs[0]
        try alice.refuse(bob.write("On the oldest", to: alice, at: 0), from: bob)
        bob.records = bobs[7]
        XCTAssertEqual(try alice.read(bob.write("On the newest", to: alice, at: 0), from: bob), "On the newest")
    }

    /// The one that has just opened a message is the oldest, and what it keeps now makes the list too large.
    func testTheSessionThatOpenedAMessageMayBeTheOneToGo() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        var bobs: [SignalRecords] = []
        for _ in 1...7 {
            _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
            bobs.append(bob.records)
            try alice.claim(from: bob, at: 0)
        }
        for records in bobs.dropFirst() {
            bob.records = records
            _ = try alice.read(bob.write("At last", to: alice, after: 2000), from: bob)
        }
        let before = try alice.setAside(for: bob)
        XCTAssertEqual(before.count, 7)
        bob.records = bobs[0]
        let packet = try bob.write("On the oldest", to: alice, after: 2000)
        XCTAssertEqual(try alice.read(packet, from: bob), "On the oldest")
        XCTAssertEqual(try alice.setAside(for: bob), Array(before.prefix(6)))
        try alice.refuse(packet, from: bob, "A second time")
    }

    /// Bob goes on sending first messages until he gets an answer.
    func testAFirstMessageForASetAsideSessionBuildsNoOther() throws {
        for isLastResort in [false, true] {
            let (alice, bob) = try phones(), name = isLastResort ? "last resort" : "ordinary"
            let bundle = try isLastResort ? alice.lastResort(at: 0) : alice.act { try $0.bootstrap() }
            try bob.start(with: bundle, at: 0)
            let packets = try (1...3).map { try bob.write("\($0)", to: alice, at: 0) }
            XCTAssertEqual(Set(packets.map(\.kind)), [3])
            XCTAssertEqual(try alice.read(packets[0], from: bob), "1")
            try alice.claim(from: bob, at: 0)
            XCTAssertEqual(try Saved(alice.records).keys(bundle.oneTimeID), isLastResort ? 3 : 0, name)

            let before = try Saved(alice.records)
            try alice.refuse(packets[0], from: bob, name)
            for (index, packet) in packets.enumerated().dropFirst() {
                XCTAssertEqual(try alice.read(packet, from: bob), "\(index + 1)", name)
                try alice.refuse(packet, from: bob, name)
            }
            let after = try Saved(alice.records)
            XCTAssertEqual(after.sessions, before.sessions, "\(name): the new session isn't touched")
            XCTAssertEqual(after.setAside?[bob.id]?.count, 1, name)
        }
    }

    func testWhatNoSessionOpensLeavesNoTrace() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        for _ in 1...3 { try alice.claim(from: bob, at: 0) }
        let sealed = try bob.write("Fine", to: alice, at: 0)
        var broken = sealed.bytes
        broken[broken.count - 1] ^= 1
        try alice.refuse(Packet(kind: sealed.kind, bytes: broken), from: bob, "Damaged")
        try alice.refuse(Packet(kind: sealed.kind, bytes: Data([1, 2])), from: bob, "Not a packet")
        let spent = try alice.act { try $0.bootstrap() }
        var saved = try Saved(alice.records)
        saved.kyber[spent.oneTimeID] = nil
        alice.records = try saved.records()
        try bob.start(with: spent, at: 0)
        try alice.refuse(bob.write("Too late", to: alice, at: 0), from: bob, "Its keys are gone")
        XCTAssertEqual(try alice.read(sealed, from: bob), "Fine")

        // Whatever is wrong with the current session says nothing about the packet, or about the others.
        saved = try Saved(alice.records)
        saved.sessions[bob.id] = Data([255])
        alice.records = try saved.records()
        let engine = alice.engine
        XCTAssertThrowsError(try engine.open(sealed, from: bob.id)) { XCTAssertFalse($0 is UnreadablePacket, "\($0)") }
        // A new session would hide what is wrong, and what Bob sends would count as unreadable.
        XCTAssertThrowsError(try engine.establish(bob.act { try $0.bootstrap() }, now: 0))
        XCTAssertEqual(try engine.records(), alice.records)
    }

    /// Nothing is wrong with what Bob sends. One of the three that Alice has set aside can't be read, and the oldest is
    /// the one he writes on.
    func testAReplacedSessionThatCannotBeReadCostsNoMessage() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        for _ in 1...3 { try alice.claim(from: bob, at: 0) }
        let intact = alice.records, sealed = try bob.write("Fine", to: alice, at: 0)
        for damaged in 0...2 {
            var saved = try Saved(intact)
            saved.setAside?[bob.id]?[damaged] = Data([255])
            alice.records = try saved.records()
            if damaged < 2 {
                XCTAssertEqual(try alice.read(sealed, from: bob), "Fine", "\(damaged)")
                XCTAssertEqual(try alice.setAside(for: bob)[damaged], Data([255]))
            } else {
                let engine = alice.engine
                XCTAssertThrowsError(try engine.open(sealed, from: bob.id)) { XCTAssertFalse($0 is UnreadablePacket, "\($0)") }
                XCTAssertEqual(try engine.records(), alice.records)
            }
        }
        alice.records = intact
        XCTAssertEqual(try alice.read(sealed, from: bob), "Fine")
    }

    /// libsignal checks a bundle once the old session has been set aside.
    func testABundleThatSignalRefusesChangesNothing() throws {
        let (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        for _ in 1...2 { try alice.claim(from: bob, at: 0) }
        let sealed = try bob.write("Still here", to: alice, at: 0)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(bob.act { try $0.bootstrap() })) as? [String: Any])
        var key = try XCTUnwrap(fields["signed"] as? [String: Any])
        key["signature"] = Data(repeating: 1, count: 64).base64EncodedString()
        fields["signed"] = key
        let bundle = try JSONDecoder().decode(PublicBundle.self, from: JSONSerialization.data(withJSONObject: fields))
        let engine = alice.engine
        XCTAssertThrowsError(try engine.establish(bundle, now: 0))
        XCTAssertEqual(try engine.records(), alice.records)
        XCTAssertEqual(try engine.open(sealed, from: bob.id), Data("Still here".utf8))
        XCTAssertNoThrow(try engine.seal(Data([1]), to: bob.id, now: 0))
    }

    func testSetAsideSessionsStayOnceTheyHaveMovedOver() throws {
        let day = Self.day, (alice, bob) = try phones()
        try alice.claim(from: bob, at: 0)
        _ = try bob.read(alice.write("Hello", to: bob, at: 0), from: alice)
        let late = try (0...3).map { try bob.write("Late \($0)", to: alice, at: 31 * day) }
        for n in 1...3 { try alice.claim(from: bob, at: Int64(n) * 31 * day) }
        XCTAssertEqual(try alice.read(late[0], from: bob), "Late 0")
        _ = try bob.read(alice.write("Over here", to: bob, at: 93 * day), from: alice)
        XCTAssertEqual(try alice.read(bob.write("Coming", to: alice, at: 93 * day), from: bob), "Coming")
        XCTAssertTrue(alice.canWrite(to: bob, at: 4000 * day))
        for (packet, days) in zip(late.dropFirst(), [Int64(1), 7, 400]) {
            alice.records.dropReplacedLastResorts(now: (93 + days) * day)
            _ = try bob.read(alice.write("More", to: bob, at: (93 + days) * day), from: alice)
            _ = try alice.read(bob.write("More", to: alice, at: (93 + days) * day), from: bob)
            XCTAssertTrue(try alice.read(packet, from: bob).hasPrefix("Late"), "\(days) days later")
            XCTAssertEqual(try alice.setAside(for: bob).count, 3)
        }
    }

    /// Alice writes every day. Bob was away since they both first wrote, and nobody read that. He is back within 30
    /// hours of her claim, and writes before he reads. The newest message comes first, so her last one from before the
    /// claim can take him back to a session that she has replaced.
    func testTheyCanGoBackToASessionThatWasReplaced() throws {
        let hour = Self.day / 24, claimed = 30 * Self.day + hour
        var wentBack = 0
        for round in 1...40 {
            let (alice, bob) = try phones()
            try alice.claim(from: bob, at: 0)
            try bob.claim(from: alice, at: 0)
            let old = try alice.write("Yesterday", to: bob, at: claimed - 3 * hour)
            try alice.claim(from: bob, at: claimed)
            let new = try alice.write("Today", to: bob, at: claimed + hour)
            let back = claimed + Int64(1 + round % 20) * hour
            try bob.claim(from: alice, at: back)
            XCTAssertEqual(try alice.read(bob.write("I'm back", to: alice, at: back), from: bob), "I'm back")
            for (packet, text) in [(new, "Today"), (old, "Yesterday")] { XCTAssertEqual(try bob.read(packet, from: alice), text) }
            let before = try alice.setAside(for: bob)
            for days in [Int64(0), 1, 3, 10, 29] {
                let now = back + days * Self.day
                XCTAssertEqual(try alice.read(bob.write("Day \(days)", to: alice, at: now), from: bob), "Day \(days)")
            }
            if try alice.setAside(for: bob) != before { wentBack += 1 }
        }
        XCTAssertGreaterThan(wentBack, 0, "About two of three do")
    }

    /// The counter that makes libsignal close a session goes with the record. At its limit it closes the one that
    /// Alice no longer sends on anyway.
    func testSignalCanCloseASessionThatIsSetAside() throws {
        let (alice, bob) = try stuck()
        for _ in 1...2 {
            _ = try alice.write("Never arrives", to: bob, at: 0)
            _ = try alice.read(bob.write("Hm", to: alice, at: 0), from: bob)
        }
        let late = try alice.write("Arrives late", to: bob, at: 0)
        try alice.claim(from: bob, at: 0)
        for n in 1...8 { XCTAssertEqual(try alice.read(bob.write("\(n)", to: alice, at: 0), from: bob), "\(n)") }
        XCTAssertEqual(try bob.read(late, from: alice), "Arrives late")
        for n in 9...12 { XCTAssertEqual(try alice.read(bob.write("\(n)", to: alice, at: 0), from: bob), "\(n)") }
    }

    func testForgettingSomeoneForgetsEverySession() throws {
        let (alice, bob) = try phones(), carol = Phone()
        try alice.meet(carol)
        try carol.meet(alice)
        for peer in [bob, carol] {
            try alice.claim(from: peer, at: 0)
            _ = try peer.read(alice.write("Hello", to: peer, at: 0), from: alice)
            for _ in 1...3 { try alice.claim(from: peer, at: 0) }
        }
        alice.records.forgetSession(with: bob.id)
        XCTAssertFalse(alice.records.hasSession(with: bob.id))
        XCTAssertEqual(try [bob, carol].map { try alice.setAside(for: $0).count }, [0, 3])
        try alice.refuse(bob.write("Anyone?", to: alice, at: 0), from: bob)
        XCTAssertEqual(try alice.read(carol.write("Me", to: alice, at: 0), from: carol), "Me")
    }

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    /// Both come and go at random for a year and a half, and are away for up to 75 days. As in a sync, each claims and
    /// writes before it reads, and at times reads only half. The relay keeps a message for a day, and lists the oldest
    /// first. Every other pair reads the newest first, as nothing here may depend on that. Some claims get the
    /// last-resort bundle, of which each publishes a new one after two days.
    func testNothingIsLostHoweverTwoPhonesComeAndGo() throws {
        final class Side {
            let phone = Phone()
            var inbox: [(packet: Packet, sent: Int64)] = [], awayUntil: Int64 = 0, isChatty = false
            var offered: PublicBundle?, publishes: Int64 = 0
        }
        let day = Self.day
        var opened = 0, lastResorts = 0
        for seed in 0..<60 {
            var dice = Dice(state: UInt64(seed)), now: Int64 = 0
            let (a, b) = (Side(), Side())
            try a.phone.meet(b.phone)
            try b.phone.meet(a.phone)
            while now < 500 * day {
                now += Int64.random(in: 1...8, using: &dice) * day / 24
                for (me, other) in [(a, b), (b, a)] where now >= me.awayUntil {
                    if Int.random(in: 0..<25, using: &dice) == 0 {
                        me.awayUntil = now + Int64.random(in: 1...75, using: &dice) * day
                        me.isChatty.toggle()
                        continue
                    }
                    func maybeWrite() throws {
                        guard Int.random(in: 0..<(me.isChatty ? 2 : 12), using: &dice) == 0,
                              me.phone.canWrite(to: other.phone, at: now) else { return }
                        other.inbox.append((try me.phone.write("\(now)", to: other.phone, at: now), now))
                    }
                    if !me.phone.canWrite(to: other.phone, at: now) {
                        if let bundle = other.offered, Bool.random(using: &dice) {
                            try me.phone.start(with: bundle, at: now)
                            lastResorts += 1
                        } else { try me.phone.claim(from: other.phone, at: now) }
                    }
                    try maybeWrite()
                    var waiting = me.inbox.filter { now - $0.sent < day }
                    if !seed.isMultiple(of: 2) { waiting.reverse() }
                    let read = Int.random(in: 0..<4, using: &dice) == 0 ? waiting.count / 2 : waiting.count
                    for (packet, sent) in waiting.prefix(read) {
                        XCTAssertEqual(try? me.phone.read(packet, from: other.phone), "\(sent)", "\(seed), day \(now / day)")
                        opened += 1
                    }
                    me.inbox = waiting.dropFirst(read).sorted { $0.sent < $1.sent }
                    if now >= me.publishes {
                        me.phone.records.dropReplacedLastResorts(now: now)
                        me.offered = try me.phone.lastResort(at: now)
                        me.publishes = now + 2 * day
                    }
                    try maybeWrite()
                }
            }
        }
        XCTAssertGreaterThan(opened, 1000)
        XCTAssertGreaterThan(lastResorts, 50)
    }

    // MARK: Last-resort bundles

    /// Someone who publishes a last-resort bundle, and two people who may both be given it.
    private struct Trio {
        let alice = UUID(), bob = UUID(), carol = UUID()
        let bundle: PublicBundle
        /// Bob's, once the relay has the bundle.
        let records: SignalRecords
        private let starts: [UUID: SignalRecords]
        let known: [UUID: Data]

        init() throws {
            let b = SignalEngine(id: bob, records: .init(), pins: [:])
            bundle = try XCTUnwrap(b.lastResort(now: 0))
            var records = try b.records()
            records.settleLastResort(bundle, taken: true, now: 0)
            self.records = records
            var starts: [UUID: SignalRecords] = [:], known: [UUID: Data] = [:]
            for id in [alice, carol] {
                let engine = SignalEngine(id: id, records: .init(), pins: [:])
                known[id] = try engine.bootstrap().identityKey
                starts[id] = try engine.records()
            }
            self.starts = starts
            self.known = known
        }

        /// The first message of a new session from one of the two.
        func first(_ text: String, from sender: UUID) throws -> Packet {
            let engine = SignalEngine(id: sender, records: try XCTUnwrap(starts[sender]), pins: [bob: bundle.identityKey])
            try engine.establish(bundle)
            return try engine.seal(Data(text.utf8), to: bob)
        }

        func open(_ packet: Packet, from sender: UUID, with records: SignalRecords,
                  pins: [UUID: Data]? = nil) throws -> (text: String, records: SignalRecords) {
            let engine = SignalEngine(id: bob, records: records, pins: pins ?? known)
            let bytes = try engine.open(packet, from: sender)
            return (String(decoding: bytes, as: UTF8.self), try engine.records())
        }
    }

    func testTwoPeopleGetThroughWithTheSameLastResortBundle() throws {
        let trio = try Trio()
        let hello = try trio.first("Hello", from: trio.alice), hi = try trio.first("Hi", from: trio.carol)
        let first = try trio.open(hello, from: trio.alice, with: trio.records)
        XCTAssertEqual(first.text, "Hello")
        let second = try trio.open(hi, from: trio.carol, with: first.records)
        XCTAssertEqual(second.text, "Hi")
        XCTAssertTrue(second.records.hasSession(with: trio.alice) && second.records.hasSession(with: trio.carol))
    }

    /// libsignal refuses a repeat only while it still has the session. The rest is up to this phone.
    func testAFirstMessageToALastResortBundleIsAcceptedOnce() throws {
        let trio = try Trio(), hello = try trio.first("Hello", from: trio.alice)
        let opened = try trio.open(hello, from: trio.alice, with: trio.records).records
        var forgotten = opened
        forgotten.forgetSession(with: trio.alice)
        var outrun = opened
        for index in 1...4 {
            outrun = try trio.open(trio.first("Newer \(index)", from: trio.alice), from: trio.alice, with: outrun).records
        }
        // Someone who has Alice's key under another account, as the relay could claim. libsignal refuses that one
        // before it asks about the base key, because both IDs are part of what it authenticates. So this says
        // nothing about the list. It is here because nobody may get through that way, whichever of the two stops them.
        let other = UUID(), posing = [other: try XCTUnwrap(trio.known[trio.alice])]
        for (name, sender, records, pins) in [("at once", trio.alice, opened, trio.known),
                                              ("after its session was forgotten", trio.alice, forgotten, trio.known),
                                              ("after four newer sessions", trio.alice, outrun, trio.known),
                                              ("from someone else", other, opened, posing)] {
            let engine = SignalEngine(id: trio.bob, records: records, pins: pins)
            XCTAssertThrowsError(try engine.open(hello, from: sender), name) { XCTAssertTrue($0 is UnreadablePacket, "\(name): \($0)") }
            XCTAssertEqual(try engine.records(), records, name)
        }
    }

    func testAFirstMessageThatWasOpenedButNeverSavedOpensAgain() throws {
        let trio = try Trio(), hello = try trio.first("Hello", from: trio.alice)
        for _ in 0..<2 { XCTAssertEqual(try trio.open(hello, from: trio.alice, with: trio.records).text, "Hello") }
    }

    func testOnlyALastResortBundleKeepsItsKeysThroughUse() throws {
        let trio = try Trio(), id = trio.bundle.oneTimeID
        let bob = SignalEngine(id: trio.bob, records: trio.records, pins: trio.known)
        let ordinary = try bob.bootstrap(), newer = try XCTUnwrap(bob.lastResort(now: 2 * Self.day))
        var records = try bob.records()
        records.settleLastResort(newer, taken: true, now: 2 * Self.day)
        XCTAssertEqual(try Saved(records).lastResort?[id]?.replaced, 2 * Self.day)
        records = try trio.open(trio.first("Hello", from: trio.alice), from: trio.alice, with: records).records
        let carol = SignalEngine(id: trio.carol, records: .init(), pins: [trio.bob: ordinary.identityKey])
        let key = try carol.bootstrap().identityKey
        try carol.establish(ordinary)
        records = try trio.open(carol.seal(Data("Hi".utf8), to: trio.bob), from: trio.carol, with: records,
                                pins: [trio.carol: key]).records
        let saved = try Saved(records)
        XCTAssertEqual([id, newer.oneTimeID, ordinary.oneTimeID].map(saved.keys), [3, 3, 0])
        XCTAssertEqual(saved.lastResort?.mapValues(\.accepted.count), [id: 1, newer.oneTimeID: 0])
    }

    func testLastResortBundlesAreTheSameAfterARestart() throws {
        let trio = try Trio(), first = trio.bundle.oneTimeID
        let packets = try [trio.alice, trio.carol].map { ($0, try trio.first("Hello", from: $0)) }
        var records = trio.records
        for (sender, packet) in packets { records = try trio.open(packet, from: sender, with: records).records }
        var bob = SignalEngine(id: trio.bob, records: records, pins: [:])
        let second = try XCTUnwrap(bob.lastResort(now: 2 * Self.day))
        records = try bob.records()
        records.settleLastResort(second, taken: true, now: 2 * Self.day)
        bob = SignalEngine(id: trio.bob, records: records, pins: [:])
        let third = try XCTUnwrap(bob.lastResort(now: 4 * Self.day))
        records = try bob.records()

        // As the vault does it.
        var restored = try PropertyListDecoder().decode(SignalRecords.self, from: PropertyListEncoder().encode(records))
        XCTAssertEqual(restored, records)
        let known = try XCTUnwrap(Saved(restored).lastResort)
        XCTAssertEqual(known.mapValues(\.accepted.count), [first: 2, second.oneTimeID: 0, third.oneTimeID: 0])
        XCTAssertEqual(known.compactMapValues(\.replaced), [first: 2 * Self.day])
        XCTAssertEqual(known.filter(\.value.isOffered).map(\.key), [second.oneTimeID])
        XCTAssertEqual(try SignalEngine(id: trio.bob, records: restored, pins: [:]).lastResort(now: 4 * Self.day), third)
        for (sender, packet) in packets {
            restored.forgetSession(with: sender)
            XCTAssertThrowsError(try trio.open(packet, from: sender, with: restored)) { XCTAssertTrue($0 is UnreadablePacket) }
            XCTAssertEqual(try trio.open(trio.first("New", from: sender), from: sender, with: restored).text, "New")
        }
    }

    /// Vaults from before Build 14, and those from a phone that went back to such a build.
    func testABundleWithoutItsMarkIsLikeAnyOther() throws {
        let trio = try Trio()
        var old = try Saved(trio.records)
        XCTAssertNotNil(old.lastResort)
        old.lastResort = nil
        let bytes = try PropertyListEncoder().encode(old.records())
        XCTAssertNil(bytes.range(of: Data("lastResort".utf8)))
        let records = try PropertyListDecoder().decode(SignalRecords.self, from: bytes)
        XCTAssertEqual(try Saved(records).keys(trio.bundle.oneTimeID), 3)
        let used = try trio.open(trio.first("Hello", from: trio.alice), from: trio.alice, with: records).records
        XCTAssertEqual(try Saved(used).keys(trio.bundle.oneTimeID), 0)
        XCTAssertThrowsError(try trio.open(trio.first("Hi", from: trio.carol), from: trio.carol, with: used)) {
            XCTAssertTrue($0 is UnreadablePacket)
        }
        XCTAssertNotNil(try SignalEngine(id: trio.bob, records: used, pins: [:]).lastResort(now: 0))
    }

    func testAReplacedLastResortBundleGoesAfter32DaysWithItsKeysAndItsList() throws {
        let trio = try Trio(), id = trio.bundle.oneTimeID, replaced = 3 * Self.day
        let bob = SignalEngine(id: trio.bob, records: trio.records, pins: [:])
        let newer = try XCTUnwrap(bob.lastResort(now: replaced))
        var records = try bob.records()
        records.settleLastResort(newer, taken: true, now: replaced)
        let hello = try trio.first("Hello", from: trio.alice)
        records = try trio.open(hello, from: trio.alice, with: records).records
        records.forgetSession(with: trio.alice)

        records.dropReplacedLastResorts(now: replaced + 32 * Self.day - 1)
        XCTAssertEqual(try Saved(records).keys(id), 3)
        XCTAssertEqual(try Saved(records).lastResort?[id]?.accepted.count, 1)
        XCTAssertEqual(try trio.open(trio.first("Hi", from: trio.carol), from: trio.carol, with: records).text, "Hi")

        records.dropReplacedLastResorts(now: replaced + 32 * Self.day)
        let saved = try Saved(records)
        XCTAssertEqual([id, newer.oneTimeID].map(saved.keys), [0, 3])
        XCTAssertEqual(saved.lastResort.map { Set($0.keys) }, [newer.oneTimeID])
        for packet in [hello, try trio.first("Late", from: trio.alice)] {
            XCTAssertThrowsError(try trio.open(packet, from: trio.alice, with: records)) { XCTAssertTrue($0 is UnreadablePacket) }
        }
        records.dropReplacedLastResorts(now: 400 * Self.day)
        XCTAssertEqual(try Saved(records).keys(newer.oneTimeID), 3, "Nothing has replaced this one")
    }

    private static let day: Int64 = 86_400_000
}
