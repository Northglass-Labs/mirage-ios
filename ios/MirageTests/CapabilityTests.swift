import Foundation
import SignalKit
import Synchronization
import XCTest
@testable import Mirage

/// Answers capability requests like the relay. `latest` is the newest version it knows.
private actor CapabilityRelay {
    struct Lookup: Equatable {
        let version: Int
        let ids: [String]
    }

    let groups = GroupMailbox()
    private let latest: Int
    private var versions: [String: Int] = [:]
    private var failure: Int?
    private var extra: [String] = []
    private(set) var lookups: [Lookup] = []

    init(latest: Int = 3) { self.latest = latest }

    func advertise(_ peers: [UUID], _ version: Int) { for peer in peers { versions[peer.relayID] = version } }
    func version(of peer: UUID) -> Int? { versions[peer.relayID] }
    func fail(_ status: Int?) { failure = status }
    func add(_ peer: UUID) { extra.append(peer.relayID) }
    func forget() { lookups = [] }

    func respond(_ request: URLRequest) async throws -> (Int, Data) {
        guard request.url?.lastPathComponent == "video-capability" else { return try await groups.respond(request) }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["version", "ids"])
        let version = try XCTUnwrap(body["version"] as? Int), ids = try XCTUnwrap(body["ids"] as? [String])
        lookups.append(Lookup(version: version, ids: ids))
        if let failure { return (failure, Data()) }
        guard (1...latest).contains(version), ids.count <= 16, Set(ids).count == ids.count else { return (400, Data()) }
        let sender = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
        versions[sender] = max(versions[sender] ?? 0, version)
        let supported = ids.filter { (versions[$0] ?? 0) >= version } + extra
        return (200, try JSONSerialization.data(withJSONObject: ["supported": supported]))
    }
}

@MainActor
final class CapabilityTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func client(_ server: CapabilityRelay) throws -> Relay {
        let card = Card(id: UUID(), identityKey: Data(repeating: 1, count: 33))
        return try Relay(base: URL(string: "https://fixture.invalid")!) { try await server.respond($0) }
            .authenticated(Account(card: card, credential: Data([1]), pending: []))
    }

    private func phones(_ server: CapabilityRelay) async throws -> [GroupPhone] {
        let (a, b, c, d) = try await server.groups.phones(namespaces)
        return try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { try await server.respond($0) })
        }
    }

    private func seal(_ phone: GroupPhone) throws -> SealedVideo {
        let files = try phone.vault.videoFiles
        let url = try files.newRecording(reserving: 29)
        try Data(repeating: 7, count: 29).write(to: url, options: .completeFileProtection)
        return try files.sealRecording(file: url, id: UUID())
    }

    func testEachFormatNamesTheVersionItNeeds() {
        for (quality, level) in [(VideoQuality.uhd30, Capability.video), (.hd60, .video), (.hd30, .build7)] {
            XCTAssertEqual(VideoMetadata(quality: quality, durationMS: 1_000, hasAudio: true).capability, level)
        }
        // Build 6 would leave the text out without a word.
        let caption = SnapCaption(text: "Hello", y: 0.5)
        for quality in VideoQuality.allCases {
            XCTAssertEqual(VideoMetadata(quality: quality, durationMS: 1_000, hasAudio: true, caption: caption).capability, .build7)
            let drawing = SnapDrawing([.init(color: [0, 0, 0], width: 0.01, points: [.zero])])
            XCTAssertEqual(VideoMetadata(quality: quality, durationMS: 1_000, hasAudio: true, drawing: drawing).capability, .build7)
        }
        XCTAssertEqual(Capability.video.rawValue, 1)
        XCTAssertEqual(Capability.build7.rawValue, 2)
        XCTAssertEqual(Capability.stories.rawValue, 3)
    }

    func testLookupOfTwentyPeersMakesTwoRequests() async throws {
        let server = CapabilityRelay()
        let peers = (0..<20).map { _ in UUID() }
        await server.advertise(Array(peers[0..<3]), 1)
        await server.advertise(Array(peers[10..<18]), 2)
        await server.add(UUID())
        let client = try client(server)
        let current = try await client.supporting(peers, .build7)
        XCTAssertEqual(current, Set(peers[10..<18]), "Ignore an account nobody asked about")
        let requests = await server.lookups
        XCTAssertEqual(requests.map(\.ids.count), [16, 4])
        XCTAssertEqual(requests.flatMap(\.ids), peers.map(\.relayID))
        XCTAssertEqual(Set(requests.map(\.version)), [2])
        let either = try await client.supporting(peers, .video)
        XCTAssertEqual(either, Set(peers[0..<3] + peers[10..<18]))
    }

    func testOlderRelayStillAdvertisesVersionOne() async throws {
        let server = CapabilityRelay(latest: 1)
        let friend = UUID()
        await server.advertise([friend], 1)
        let client = try client(server)
        let build7 = try await client.supporting((0..<20).map { _ in UUID() } + [friend], .build7)
        XCTAssertTrue(build7.isEmpty)
        let requests = await server.lookups
        XCTAssertEqual(requests.map(\.version), [2, 1], "One refusal is enough")
        XCTAssertEqual(requests.last?.ids, [])
        let video = try await client.supporting([friend], .video)
        XCTAssertEqual(video, [friend])
    }

    func testOnlyAMissingRouteMeansUnsupported() async throws {
        let server = CapabilityRelay()
        let client = try client(server)
        await server.fail(404)
        for level in [Capability.video, .build7] {
            let found = try await client.supporting([UUID()], level)
            XCTAssertTrue(found.isEmpty)
        }
        for (status, level) in [(500, Capability.build7), (401, .build7), (400, .video)] {
            await server.fail(status)
            do {
                _ = try await client.supporting([UUID()], level)
                XCTFail("\(status) says nothing about the recipients")
            } catch Relay.Failure.status(status) {}
        }
    }

    func testSyncCachesFriendsAndGroupMembersOnBuild7() async throws {
        let server = CapabilityRelay()
        let phones = try await phones(server)
        let (a, b, c, d) = (phones[0], phones[1], phones[2], phones[3])
        let group = try await a.service.create(title: "Club", peers: [b.id, c.id])
        try await b.service.refresh()
        await server.advertise([a.id, c.id], 2)
        await server.advertise([d.id], 1)

        try await a.sync()
        let first = try await a.state()
        XCTAssertEqual(first.build7Peers, [c.id])
        // B knows C only through the group.
        try await b.sync()
        let member = try await b.state()
        XCTAssertNotNil(member.groups[group])
        XCTAssertEqual(member.build7Peers, [a.id, c.id])
        let upgraded = await server.version(of: b.id)
        XCTAssertEqual(upgraded, 3, "A sync advertises this version")
        XCTAssertNil(first.storyPeers)
        XCTAssertEqual(member.storyPeers, [a.id], "Only friends ever get a story")

        await server.advertise([d.id], 2)
        await server.forget()
        try await a.sync()
        let next = try await a.state()
        XCTAssertEqual(next.build7Peers, [b.id, c.id, d.id])
        XCTAssertEqual(next.storyPeers, [b.id])
        var asked = await server.lookups
        XCTAssertEqual(asked.map(\.version), [3, 2])
        XCTAssertEqual(asked.map { Set($0.ids) }, [[b.id.relayID, c.id.relayID, d.id.relayID], [d.id.relayID]],
                       "Whoever has stories has the rest too")

        await server.forget()
        try await a.sync()
        asked = await server.lookups
        XCTAssertEqual(asked.map(\.version), [3])
        XCTAssertEqual(asked.map { Set($0.ids) }, [[c.id.relayID, d.id.relayID]], "Ask again only about the others")

        await server.advertise([c.id, d.id], 3)
        try await a.sync()
        await server.forget()
        try await a.sync()
        asked = await server.lookups
        XCTAssertEqual(asked, [.init(version: 3, ids: [])])
    }

    func testAnAnswerThatWasNotStoredIsAskedForAgain() async throws {
        let server = CapabilityRelay(), phones = try await phones(server), a = phones[0]
        let friends = Set(phones.dropFirst().map(\.id)), full = Mutex(false), answers = Mutex(0)
        await server.advertise(Array(friends), 3)
        let vault = try Vault(namespace: a.namespace, replace: { source, target in
            if full.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            guard rename(source.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        let relay = try Relay(base: a.relay.base) { request in
            let answer = try await server.respond(request)
            if request.url?.lastPathComponent == "video-capability", answers.withLock({ $0 += 1; return $0 }) == 1 {
                full.withLock { $0 = true }
            }
            return answer
        }
        let exchange = Exchange(vault: vault, relay: relay), start = Date()
        func known() async throws -> Set<UUID>? { try await vault.inspect { state, _ in state.storyPeers } }
        try await exchange.sync(now: start)
        XCTAssertTrue(full.withLock { $0 })
        full.withLock { $0 = false }
        var found = try await known()
        XCTAssertNil(found, "There was no room for the answer")

        await server.forget()
        try await exchange.sync(now: start + 1)
        found = try await known()
        XCTAssertEqual(found, friends)
        await server.forget()
        try await exchange.sync(now: start + 2)
        let asked = await server.lookups
        XCTAssertEqual(asked, [], "This answer was stored")
    }

    func testARelayWithoutStoriesStillLearnsBuild7() async throws {
        let server = CapabilityRelay(latest: 2)
        let phones = try await phones(server)
        let (a, b) = (phones[0], phones[1])
        await server.advertise([b.id], 2)
        try await a.sync()
        let state = try await a.state(), version = await server.version(of: a.id)
        XCTAssertEqual(state.build7Peers, [b.id])
        XCTAssertNil(state.storyPeers)
        XCTAssertEqual(version, 2)
    }

    func testSyncAsksNothingAboutABlockedIdentity() async throws {
        let server = CapabilityRelay()
        let phones = try await phones(server)
        let (a, b) = (phones[0], phones[1])
        await server.advertise(phones.map(\.id), 2)
        try await a.vault.transaction { $0.suspend(b.id) }
        try await a.sync()
        let state = try await a.state()
        XCTAssertEqual(state.build7Peers, Set(phones[2...].map(\.id)))
        let asked = await server.lookups
        XCTAssertFalse(asked.contains { $0.ids.contains(b.id.relayID) })
    }

    func testOlderRelaySyncKeepsChatAndShortVideoWorking() async throws {
        let server = CapabilityRelay(latest: 1)
        let phones = try await phones(server)
        let (a, b) = (phones[0], phones[1])
        try await b.sync()
        try await a.sync()
        let state = try await a.state()
        XCTAssertNil(state.build7Peers)
        let ultra = try await a.exchange.supportsVideo(to: .direct(b.id), needs: .video)
        XCTAssertTrue(ultra)
        let long = try await a.exchange.supportsVideo(to: .direct(b.id), needs: .build7)
        XCTAssertFalse(long)
    }

    func testCapabilityCacheIsMissingFromOlderState() throws {
        var state = LocalState()
        let old = try PropertyListEncoder().encode(state)
        let fields = try PropertyListSerialization.propertyList(from: old, format: nil) as? [String: Any]
        XCTAssertNil(try XCTUnwrap(fields)["build7Peers"])
        XCTAssertNil(try PropertyListDecoder().decode(LocalState.self, from: old).build7Peers)
        let peer = UUID()
        state.build7Peers = [peer]
        let saved = try PropertyListDecoder().decode(LocalState.self, from: PropertyListEncoder().encode(state))
        XCTAssertEqual(saved.build7Peers, [peer])
    }

    // A Build 6 phone rejects 1080p at 30 fps, so no path may queue it for one.
    func testVersionOneFriendCanReceive4KButNever1080p() async throws {
        let server = CapabilityRelay()
        let phones = try await phones(server)
        let (a, b) = (phones[0], phones[1])
        await server.advertise([b.id], 1)
        let ultra = VideoMetadata(quality: .uhd30, durationMS: 2_000, hasAudio: true)
        let long = VideoMetadata(quality: .hd30, durationMS: 90_000, hasAudio: true)
        let staging = try a.vault.videoFiles.staging.path

        do {
            _ = try await a.exchange.sendVideo(seal(a), draft: long, to: .direct(b.id), playback: .once,
                                               retention: .once, expectedPolicy: nil, audience: nil)
            XCTFail("Build 6 cannot play this")
        } catch VideoTransfer.Failure.unsupported {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging), [])

        // A check made for 4K says nothing about 1080p.
        let review = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil, needs: ultra.capability)
        do {
            _ = try await a.exchange.sendVideo(seal(a), draft: long, reviewed: review, playback: .once,
                                               retention: .once, expectedPolicy: nil)
            XCTFail("The recipient was checked for another format")
        } catch VideoTransfer.Failure.unsupported {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging), [])
        let empty = try await a.state()
        XCTAssertTrue(empty.videoOutbox.isEmpty && empty.history.isEmpty)

        _ = try await a.exchange.sendVideo(seal(a), draft: ultra, reviewed: review, playback: .once,
                                           retention: .once, expectedPolicy: nil)
        await server.advertise([b.id], 2)
        _ = try await a.exchange.sendVideo(seal(a), draft: long, to: .direct(b.id), playback: .once,
                                           retention: .once, expectedPolicy: nil, audience: nil)
        let queued = try await a.state()
        XCTAssertEqual(queued.videoOutbox.count, 2)
    }

    func testVersionOneFriendNeverGetsText() async throws {
        let server = CapabilityRelay()
        let phones = try await phones(server)
        let (a, b) = (phones[0], phones[1])
        await server.advertise([b.id], 1)
        let plain = VideoMetadata(quality: .uhd30, durationMS: 2_000, hasAudio: true)
        let captioned = VideoMetadata(quality: .uhd30, durationMS: 2_000, hasAudio: true,
                                      caption: SnapCaption(text: "Hello", y: 0.5))
        let review = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil, needs: plain.capability)
        do {
            _ = try await a.exchange.sendVideo(seal(a), draft: captioned, reviewed: review, playback: .once,
                                               retention: .once, expectedPolicy: nil)
            XCTFail("The recipient was checked without the text")
        } catch VideoTransfer.Failure.unsupported {}
        do {
            _ = try await a.exchange.sendVideo(seal(a), draft: captioned, to: .direct(b.id), playback: .once,
                                               retention: .once, expectedPolicy: nil, audience: nil)
            XCTFail("Build 6 would not show the text")
        } catch VideoTransfer.Failure.unsupported {}
        let empty = try await a.state()
        XCTAssertTrue(empty.videoOutbox.isEmpty && empty.history.isEmpty)
        await server.advertise([b.id], 2)
        _ = try await a.exchange.sendVideo(seal(a), draft: captioned, to: .direct(b.id), playback: .once,
                                           retention: .once, expectedPolicy: nil, audience: nil)
        let queued = try await a.state()
        XCTAssertEqual(queued.videoOutbox.values.map(\.needs), [.build7], "Asked again before the upload")
    }

    func testOneVersionOneMemberKeeps1080pOutOfAGroup() async throws {
        let server = CapabilityRelay()
        let phones = try await phones(server)
        let (a, b, c) = (phones[0], phones[1], phones[2])
        let group = try await a.service.create(title: "Club", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: group)
        await server.advertise([b.id], 2)
        await server.advertise([c.id], 1)
        let mixed = try await a.exchange.supportsVideo(to: .group(group), audience: roster, needs: .build7)
        XCTAssertFalse(mixed)
        let ultra = try await a.exchange.supportsVideo(to: .group(group), audience: roster, needs: .video)
        XCTAssertTrue(ultra)
    }
}
