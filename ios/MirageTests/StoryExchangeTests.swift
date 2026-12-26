import Foundation
import SignalKit
import Synchronization
import XCTest
@testable import Mirage

// Real Signal sessions and vaults. Only the relay is replaced.
@MainActor
final class StoryExchangeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = VideoMailbox()
    private let clip = StoryMedia.video(quality: .hd30, durationMS: 2_345, hasAudio: true)
    private let bytes = Data(repeating: 7, count: 5_000)

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func phones() async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupPhone) {
        func connected(_ phone: GroupPhone) throws -> GroupPhone {
            let relay = try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) }
            return GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault, relay: relay)
        }
        let (a, b, c, d) = try await mail.groups.phones(namespaces)
        return try (connected(a), connected(b), connected(c), connected(d))
    }

    /// Pass the exchange that something else is using. Only one sync or load at a time goes through it.
    private func drain(_ phone: GroupPhone, now: Date = Date(), through exchange: Exchange? = nil) async throws {
        let exchange = exchange ?? phone.exchange
        for _ in 0..<12 {
            if try await !exchange.sync(now: now) { return }
        }
        XCTFail("Retry loop failed to yield")
    }

    @discardableResult
    private func post(_ phone: GroupPhone, _ media: StoryMedia = .photo, _ bytes: Data? = nil, now: Date = Date()) async throws -> Story {
        let sealed = try VideoParts.seal(bytes ?? self.bytes, in: phone.vault.videoFiles.staging, id: UUID())
        return try await phone.exchange.postStory(sealed, content: StoryContent(media: media, preview: Data([1, 2, 3])), now: now)
    }

    /// A session for both directions. The mailbox gives one only to the first phone.
    private func greet(_ a: GroupPhone, _ others: GroupPhone...) async throws {
        for phone in others { _ = try await a.exchange.sendText("Hi", to: phone.id, expectedPolicy: .initial) }
        try await drain(a)
        for phone in others { try await drain(phone) }
    }

    private func files(_ phone: GroupPhone) throws -> [String] {
        let files = try phone.vault.videoFiles
        return try [files.committed, files.staging].flatMap { try FileManager.default.contentsOfDirectory(atPath: $0.path) }
    }

    private func content(_ story: Story, on phone: GroupPhone) throws -> Data {
        try VideoParts.read(story.sealed, in: phone.vault.videoFiles.committed, limit: 10_000_000)
    }

    func testPhotoReachesEveryFriendWithOneUploadAndNoChat() async throws {
        let (a, b, c, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        let (uploads, commits) = await (mail.uploaded, mail.commits)
        XCTAssertEqual(uploads, [0])
        XCTAssertEqual(commits.count, 1)
        for phone in [b, c] {
            try await drain(phone)
            let state = try await phone.state()
            let story = try XCTUnwrap(state.stories.values.first)
            XCTAssertEqual(state.stories.count, 1)
            XCTAssertEqual(story.reference, posted.reference)
            XCTAssertEqual(story.content, posted.content)
            XCTAssertNil(story.recipients)
            XCTAssertNotNil(state.videoAssets[story.asset], "A photo loads by itself")
            XCTAssertEqual(try content(story, on: phone), bytes)
            XCTAssertTrue(state.history.isEmpty)
            XCTAssertTrue(state.videoInbox.isEmpty)
        }
        let mine = try await a.state()
        XCTAssertEqual(mine.stories[posted.asset]?.recipients?.values.filter { $0 == .sent }.count, 3)
        XCTAssertNotNil(mine.videoAssets[posted.asset], "The author can watch it too")
        XCTAssertTrue(mine.videoOutbox.isEmpty)
        XCTAssertTrue(mine.history.isEmpty)
        let acknowledged = await mail.acks
        XCTAssertEqual(acknowledged.count, 2)
    }

    func testVideoWaitsOnTheRelayUntilItIsOpened() async throws {
        let (a, b, _, _) = try await phones()
        let big = Data(repeating: 9, count: VideoManifest.clearPartSize + 10)
        let posted = try await post(a, clip, big)
        try await drain(a)
        try await drain(b)
        try await drain(b)
        var state = try await b.state()
        let story = try XCTUnwrap(state.stories.values.first)
        XCTAssertEqual(story.content.preview, posted.content.preview)
        XCTAssertNil(state.videoAssets[story.asset])
        var (reads, acks, fetches) = await (mail.reads, mail.acks, mail.fetches)
        XCTAssertTrue(reads.isEmpty && acks.isEmpty)
        XCTAssertEqual(fetches, 1)
        let parts = Parts()
        try await b.exchange.loadStory(story.reference) { parts.add($0) }
        XCTAssertEqual(parts.all, [0.5, 1])
        (reads, acks, fetches) = await (mail.reads, mail.acks, mail.fetches)
        XCTAssertEqual(reads, [0, 1])
        XCTAssertEqual(acks.count, 1)
        state = try await b.state()
        XCTAssertEqual(try content(XCTUnwrap(state.stories.values.first), on: b), big)
        try await b.exchange.loadStory(story.reference)
        let again = await mail.reads
        XCTAssertEqual(again, [0, 1], "It is here already")
    }

    func testStoriesThatWaitAreFetchedInOneSyncAfterTheChat() async throws {
        let (a, b, _, _) = try await phones()
        let start = Date()
        for index in 0..<5 { try await post(a, .photo, Data(repeating: UInt8(index), count: 5_000), now: start + Double(index)) }
        let clip = try VideoParts.seal(bytes, in: a.vault.videoFiles.staging, id: UUID())
        _ = try await a.exchange.sendVideo(clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true),
                                           to: .direct(b.id), playback: .loop, retention: .saved,
                                           expectedPolicy: .initial, audience: nil)
        let queued = try await a.state()
        let delivery = try XCTUnwrap(queued.videoOutbox[clip.assetID]?.copies.first?.deliveryID)
        try await drain(a, now: start + 5)
        let before = await mail.count("list")
        let more = try await b.exchange.sync(now: start + 6)
        XCTAssertFalse(more)
        let state = try await b.state()
        XCTAssertEqual(state.stories.count, 5)
        for story in state.stories.values { XCTAssertNotNil(state.videoAssets[story.asset]) }
        XCTAssertEqual(state.videos.count, 1)
        let (lists, acks) = await (mail.count("list"), mail.acks)
        XCTAssertEqual(lists - before, 1)
        XCTAssertEqual(acks.count, 6)
        XCTAssertEqual(acks.first, delivery.relayID, "Nobody waits for a story as for a message")
    }

    /// Someone opens a story while a sync moves a long video.
    func testASyncMakesWayForAStoryAfterItsPart() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a, clip)
        try await drain(a)
        try await drain(b)
        let long = try VideoParts.seal(Data(repeating: 9, count: 2 * VideoManifest.clearPartSize + 10),
                                       in: a.vault.videoFiles.staging, id: UUID())
        _ = try await a.exchange.sendVideo(long, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true),
                                           to: .direct(b.id), playback: .loop, retention: .saved,
                                           expectedPolicy: .initial, audience: nil)
        try await drain(a)
        let exchange = b.exchange, watching = Mutex<Task<Void, Error>?>(nil)
        await mail.interceptRead {
            watching.withLock { $0 = Task { try await exchange.loadStory(posted.reference) } }
            for _ in 0..<300 where await exchange.waiting.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        let more = try await exchange.sync(now: Date())
        XCTAssertTrue(more, "The rest of the video waits")
        try await XCTUnwrap(watching.withLock { $0 }).value
        var reads = await mail.reads
        XCTAssertEqual(reads, [0, 0], "One part of the video, then the story")
        var state = try await b.state()
        XCTAssertNotNil(try state.videoAssets[XCTUnwrap(state.story(posted.reference)).asset])
        XCTAssertTrue(state.videos.isEmpty)
        try await drain(b, through: exchange)
        reads = await mail.reads
        XCTAssertEqual(reads, [0, 0, 1, 2])
        state = try await b.state()
        XCTAssertEqual(state.videos.count, 1)
    }

    /// A story of three parts. The second phone knows it, but nobody has opened it there.
    private func postLongStory(_ a: GroupPhone, to b: GroupPhone) async throws -> ItemReference {
        let posted = try await post(a, clip, Data(repeating: 9, count: 2 * VideoManifest.clearPartSize + 10))
        XCTAssertEqual(posted.manifest.parts.count, 3)
        try await drain(a)
        try await drain(b)
        return posted.reference
    }

    /// Asks for a sync while the next part is on its way. That part arrives once the sync waits for its turn.
    private func syncDuringNextPart(_ exchange: Exchange,
                                    then act: @escaping @Sendable () async -> Void = {}) async -> Task<Bool, Error> {
        let (asked, ask) = AsyncStream<Void>.makeStream()
        await mail.interceptRead {
            ask.finish()
            for _ in 0..<300 where await exchange.waiting.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            await act()
        }
        return Task {
            for await _ in asked {}
            return try await exchange.sync(now: Date())
        }
    }

    /// Seeing a story asks for a sync, so one often waits while the next story loads.
    func testAWatchedStoryKeepsItsTurnFromPartToPart() async throws {
        let (a, b, _, _) = try await phones()
        let exchange = b.exchange
        for ahead in [false, true] {
            let story = try await postLongStory(a, to: b)
            let before = await mail.routes.count
            let sync = await syncDuringNextPart(exchange)
            try await exchange.loadStory(story, ahead: ahead)
            _ = try await sync.value
            let routes = await Array(mail.routes.dropFirst(before))
            XCTAssertEqual(routes.count { $0 == "video-read" }, 3)
            XCTAssertEqual(routes.count { $0 == "list" }, 1)
            let list = try XCTUnwrap(routes.firstIndex(of: "list")), last = try XCTUnwrap(routes.lastIndex(of: "video-read"))
            if ahead { XCTAssertLessThan(list, last, "Nobody watches this one yet") }
            else { XCTAssertGreaterThan(list, last, "A sync went between two parts") }
        }
    }

    func testAWatchedStoryThatTakesLongLetsASyncGoFirst() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await postLongStory(a, to: b)
        _ = try await a.exchange.sendText("Look at this", to: b.id, expectedPolicy: .initial)
        try await drain(a)
        let exchange = Exchange(vault: b.vault, relay: b.relay, videoTime: .zero)
        let found = Mutex<(texts: Int, complete: Bool)?>(nil)
        let before = await mail.routes.count
        let sync = await syncDuringNextPart(exchange) { [mail] in
            await mail.interceptRead {
                let state = try await b.state()
                found.withLock { $0 = (state.history.count, state.videoAssets.count > 0) }
            }
        }
        try await exchange.loadStory(story)
        _ = try await sync.value
        let second = try XCTUnwrap(found.withLock { $0 })
        XCTAssertEqual(second.texts, 1, "The text was here before the second part")
        XCTAssertFalse(second.complete)
        let routes = await mail.routes.dropFirst(before).filter { ["list", "video-read"].contains($0) }
        XCTAssertEqual(routes, ["video-read", "list", "video-read", "video-read"])
        let state = try await b.state()
        XCTAssertNotNil(try state.videoAssets[XCTUnwrap(state.story(story)).asset])
    }

    func testAStoryClosedDuringAPartLeavesItsTurnToTheSync() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await postLongStory(a, to: b)
        let exchange = b.exchange, watching = Mutex<Task<Void, Error>?>(nil)
        let before = await mail.routes.count
        let sync = await syncDuringNextPart(exchange) { watching.withLock { $0?.cancel() } }
        watching.withLock { $0 = Task { try await exchange.loadStory(story) } }
        let result = try await XCTUnwrap(watching.withLock { $0 }).result
        XCTAssertThrowsError(try result.get())
        let more = try await sync.value
        XCTAssertFalse(more)
        let routes = await mail.routes.dropFirst(before).filter { ["list", "video-read"].contains($0) }
        XCTAssertEqual(routes.prefix(3), ["video-read", "list", "video-read"], "Nobody watches any more")
        let state = try await b.state()
        XCTAssertNotNil(try state.videoAssets[XCTUnwrap(state.story(story)).asset], "They wanted to watch it")
    }

    func testInterruptedVideoGoesOnWithTheNextSync() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        try await drain(a)
        try await drain(b)
        let stored = try await b.state()
        let story = try XCTUnwrap(stored.stories.values.first)
        await mail.fail("delay")
        do {
            try await b.exchange.loadStory(story.reference)
            XCTFail("Expected a lost part")
        } catch URLError.timedOut {}
        try await drain(b, now: Date() + 60)
        let state = try await b.state()
        XCTAssertNotNil(state.videoAssets[story.asset])
    }

    private func wait(_ what: String, until condition: () async throws -> Bool) async throws {
        for _ in 0..<300 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)")
    }

    /// The relay takes longer over the next part than anyone waits.
    private func stallNextPart() async {
        await mail.interceptRead { try await Task.sleep(for: .seconds(60)) }
    }

    /// While someone watches a story, the next one loads. That alone is no reason to download it later.
    func testTheNextStoryLoadsOnlyWhileSomeoneWatches() async throws {
        let (a, b, _, _) = try await phones()
        let jpeg = try PhotoCodec.copy(PhotoCodec.seal(StoryTests.picture(90, 160))), start = Date()
        try await post(a, .photo, jpeg, now: start)
        let next = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10), now: start + 1)
        try await drain(a, now: start + 1)
        try await drain(b, now: start + 1)
        let exchange = b.exchange, player = StoryPlayer(exchange: exchange, vault: b.vault)
        player.photoTime = .seconds(60)
        func open() async throws {
            let shelf = try await b.vault.inspect { state, _ in StoryShelf(state, now: start + 2) }
            player.open(try XCTUnwrap(shelf.friends.first))
        }
        func isHere() async throws -> Bool {
            let state = try await b.state()
            return try state.videoAssets[XCTUnwrap(state.story(next.reference)).asset] != nil
        }

        await stallNextPart()
        try await open()
        try await wait("showed the photo") { player.image != nil }
        player.didDisplay()
        try await wait("looked ahead") { await self.mail.reads.count == 2 }
        player.close()
        for wait in [2.0, 90, 600] { try await drain(b, now: start + wait, through: exchange) }
        var reads = await mail.reads
        XCTAssertEqual(reads, [0, 0], "Nobody watched it")
        var here = try await isHere()
        XCTAssertFalse(here)

        // The photo was watched, so this starts at the video.
        player.clear()
        await stallNextPart()
        try await open()
        XCTAssertEqual(player.item?.id, next.reference)
        try await wait("began to load") { await self.mail.reads.count == 3 }
        player.close()
        try await drain(b, now: start + 601, through: exchange)
        here = try await isHere()
        XCTAssertTrue(here, "Someone wanted to watch it")
        reads = await mail.reads
        XCTAssertEqual(reads, [0, 0, 0, 0, 1])
    }

    func testACancelledLoadIsNoFailedOne() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        try await drain(a)
        try await drain(b)
        let exchange = b.exchange
        func waits() async throws -> VideoRetry {
            try await b.vault.transaction { state in
                let asset = try XCTUnwrap(state.story(posted.reference)?.asset)
                return try XCTUnwrap(state.videoInbox[asset]?.retry)
            }
        }
        func load(ahead: Bool) -> Task<Void, Error> {
            Task { try await exchange.loadStory(posted.reference, ahead: ahead) }
        }
        for ahead in [true, false] {
            // A sync is going on.
            await exchange.enter()
            var loading = load(ahead: ahead)
            try await wait("waited for its turn") { await !exchange.waiting.isEmpty }
            loading.cancel()
            await exchange.leave()
            var result = await loading.result
            XCTAssertThrowsError(try result.get(), "ahead \(ahead)")
            var retry = try await waits()
            XCTAssertEqual(retry, VideoRetry(), "ahead \(ahead)")
            var reads = await mail.reads
            XCTAssertEqual(reads.count, ahead ? 0 : 1, "Asked for a part that nobody waits for")

            // A part is on its way.
            await stallNextPart()
            loading = load(ahead: ahead)
            try await wait("asked for a part") { await self.mail.reads.count == (ahead ? 1 : 2) }
            loading.cancel()
            result = await loading.result
            XCTAssertThrowsError(try result.get(), "ahead \(ahead)")
            retry = try await waits()
            XCTAssertEqual(retry, VideoRetry(), "ahead \(ahead)")
            reads = await mail.reads
            XCTAssertEqual(reads.count, ahead ? 1 : 2)
        }
        // A part that was lost does count.
        await mail.fail("delay")
        do {
            try await exchange.loadStory(posted.reference)
            XCTFail("Expected a lost part")
        } catch URLError.timedOut {}
        let retry = try await waits()
        XCTAssertNotEqual(retry, VideoRetry())
    }

    /// A sync can take longer than someone looks. What they opened then comes with the next one.
    func testAStoryClosedWhileASyncWasBusyLoadsLater() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a, clip)
        try await drain(a)
        try await drain(b)
        let exchange = b.exchange
        await exchange.enter()
        let loading = Task { try await exchange.loadStory(posted.reference) }
        try await wait("waited for its turn") { await !exchange.waiting.isEmpty }
        loading.cancel()
        await exchange.leave()
        let result = await loading.result
        XCTAssertThrowsError(try result.get())
        let reads = await mail.reads
        XCTAssertTrue(reads.isEmpty, "Asked for a part that nobody waits for")
        try await drain(b, through: exchange)
        let state = try await b.state()
        XCTAssertNotNil(try state.videoAssets[XCTUnwrap(state.story(posted.reference)).asset])
    }

    func testDamagedPartsAreLoadedAgainForTheSameStory() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        await mail.fail("corrupt")
        try? await b.sync()
        try await drain(b, now: Date() + 120)
        let state = try await b.state()
        let story = try XCTUnwrap(state.story(posted.reference))
        XCTAssertEqual(state.stories.count, 1)
        XCTAssertEqual(state.stories[story.asset], story)
        XCTAssertEqual(try content(story, on: b), bytes)
    }

    /// The parts of a story, with a key that doesn't open them.
    private func forged(_ posted: Story, by a: GroupPhone, for b: GroupPhone) async throws -> Envelope {
        try await a.vault.transaction { state in
            let story = Story(asset: UUID(), author: a.id, message: UUID(), issuedAt: posted.issuedAt,
                              expiresAt: posted.expiresAt, manifest: posted.manifest,
                              key: Data(repeating: 1, count: 32), content: posted.content)
            let delivery = UUID()
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            let packet = try engine.seal(StoryPacket(story, to: b.id, delivery: delivery).encode(), to: b.id)
            state.records = try engine.records()
            return Envelope(deliveryID: delivery.relayID, recipient: b.id.relayID, expiresAt: story.expiresAt,
                            kind: packet.kind, packet: packet.bytes, attachmentID: story.manifest.attachmentID.relayID,
                            ciphertext: nil, sender: a.id.relayID, videoManifest: story.manifest)
        }
    }

    // Its parts are what the friend's message lists, so the same parts would only come again.
    func testAStorySealedWithAnotherKeyDisappears() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        try await mail.redeliver(forged(posted, by: a, for: b))
        let start = Date()
        for wait in [0.0, 1, 90, 400, 4_000] { try await drain(b, now: start + wait) }
        let (reads, fetches) = await (mail.reads, mail.fetches)
        XCTAssertEqual(reads, [0, 0], "One part for each story")
        XCTAssertEqual(fetches, 2)
        let state = try await b.state()
        XCTAssertEqual(state.stories.values.map(\.reference), [posted.reference])
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
    }

    func testWatchingAStorySealedWithAnotherKeyEndsAsUnavailable() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a, clip)
        try await drain(a)
        await mail.removeAll()
        try await mail.redeliver(forged(posted, by: a, for: b))
        try await drain(b)
        let received = try await b.state()
        let story = try XCTUnwrap(received.stories.values.first)
        do {
            try await b.exchange.loadStory(story.reference)
            XCTFail("Nothing can open it")
        } catch Viewer.Failure.unavailable {}
        let state = try await b.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty)
    }

    func testAStoryIsAcceptedOnceTheClockIsRight() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        for attempt in 1...2 {
            do {
                try await b.sync(now: Date() - 360)
                XCTFail("Expected another try later")
            } catch ChatPacket.Failure.wrongClock {}
            let state = try await b.state(), fetches = await mail.fetches
            XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty && state.videoRejections.isEmpty)
            XCTAssertEqual(fetches, attempt)
        }
        try await drain(b)
        let state = try await b.state()
        XCTAssertEqual(state.stories.values.map(\.reference), [posted.reference])
    }

    func testAStoryThatCanNeverBeReadIsSettledOnce() async throws {
        let (a, b, _, _) = try await phones()
        let posted = try await post(a)
        try await drain(a)
        /// What A's phone would send if it described this story in another way.
        func forge(_ change: @Sendable (inout [String: Any]) -> Void) async throws -> Envelope {
            try await a.vault.transaction { state in
                let delivery = UUID(), prefix = Data("mirage-story-v1\0".utf8)
                let bytes = try StoryPacket(posted, to: b.id, delivery: delivery).encode()
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes.dropFirst(prefix.count)) as? [String: Any])
                change(&fields)
                let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
                let packet = try engine.seal(prefix + JSONSerialization.data(withJSONObject: fields), to: b.id)
                state.records = try engine.records()
                return Envelope(deliveryID: delivery.relayID, recipient: b.id.relayID, expiresAt: posted.expiresAt,
                                kind: packet.kind, packet: packet.bytes, attachmentID: posted.manifest.attachmentID.relayID,
                                ciphertext: nil, sender: a.id.relayID, videoManifest: posted.manifest)
            }
        }
        await mail.removeAll()
        try await mail.redeliver(forge { $0["content"] = ["media": "something new"] })
        try await mail.redeliver(forge { $0["key"] = Data([1]).base64EncodedString() })
        let start = Date()
        for wait in [0.0, 1, 90, 400, 4_000, 80_000] {
            let result = try await b.exchange.syncAll(now: start + wait)
            XCTAssertNil(result.failure, "Nothing is wrong with the connection")
        }
        let fetches = await mail.fetches
        XCTAssertEqual(fetches, 2, "Once each")
        var state = try await b.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty && state.receipts.isEmpty)
        try await mail.redeliver(forge { _ in })
        try await drain(b, now: start + 80_001)
        state = try await b.state()
        XCTAssertEqual(state.stories.values.map(\.reference), [posted.reference])
    }

    func testStoryTheRelayNoLongerHasDisappears() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a, clip)
        try await drain(a)
        try await drain(b)
        let stored = try await b.state()
        let story = try XCTUnwrap(stored.stories.values.first)
        let packets = try await b.state().videoInbox.values.map(\.deliveryID)
        await mail.lose(packets[0])
        do {
            try await b.exchange.loadStory(story.reference)
            XCTFail("Expected it to be gone")
        } catch Viewer.Failure.unavailable {}
        try await drain(b)
        let state = try await b.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
    }

    func testOnlyFriendsWithStoriesWhoAreNotLeftOutGetIt() async throws {
        let (a, b, c, d) = try await phones()
        await mail.withoutStories(b.id)
        try await a.vault.transaction { $0.storySettings.excluded = [c.id] }
        let posted = try await post(a)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [d.id: .sent])
        let reserved = await mail.reservation
        let reservation = try JSONSerialization.jsonObject(with: XCTUnwrap(reserved)) as? [String: Any]
        let audience = try XCTUnwrap(reservation?["story"] as? [String: Any])
        XCTAssertEqual((audience["entries"] as? [[String: String]])?.map { $0["recipient"] }, [d.id.relayID])
        XCTAssertEqual(state.contacts[b.id].flatMap(state.storyAccess), .needsUpdate)
        XCTAssertEqual(state.contacts[c.id].flatMap(state.storyAccess), .excluded)
        XCTAssertEqual(state.contacts[d.id].flatMap(state.storyAccess), .included)
        let sent = await mail.requests.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertFalse(sent.contains { $0.contains("story") && $0.contains(c.id.relayID) })
    }

    private func audience(_ phone: GroupPhone) async throws -> Int {
        try await phone.vault.inspect { state, _ in StoryShelf(state, now: Date()).audience }
    }

    /// The relay takes fifty, in the order of their IDs. Those whose version isn't known are the first of all here.
    func testFriendsWhoCanGetItComeBeforeThoseWhoMightNot() async throws {
        let (a, b, c, d) = try await phones()
        let unknown = (1...3).map { UUID(uuidString: "00000000-0000-4000-8000-00000000000\($0)")! }
        let known = (4...50).map { _ in UUID() }
        try await a.vault.transaction { state in
            try StoryTests.befriend(unknown, withStories: false, in: &state)
            try StoryTests.befriend(known, in: &state)
            state.storyPeers?.formUnion([b, c, d].map(\.id))
        }
        let shown = try await audience(a)
        XCTAssertEqual(shown, Story.friendLimit)
        let posted = try await post(a)
        XCTAssertEqual(posted.recipients?.count, shown)
        // They have updated since this phone last asked, but there is no room for them.
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients,
                       Dictionary(uniqueKeysWithValues: (known + [b, c, d].map(\.id)).map { ($0, .sent) }))
    }

    /// With room, someone whose version isn't known is asked about just before the upload.
    func testSomeoneWhoHasUpdatedMeanwhileGetsItToo() async throws {
        let (a, b, c, d) = try await phones()
        try await a.vault.transaction { $0.storyPeers = [b.id, c.id] }
        let shown = try await audience(a)
        XCTAssertEqual(shown, 2)
        let posted = try await post(a)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [b.id: .sent, c.id: .sent, d.id: .sent])
        let now = try await audience(a)
        XCTAssertEqual(now, 3)
    }

    /// Until this phone's own answer has gone out, nothing can go to a new friend.
    func testAFriendWhoCannotBeReachedYetIsNotCounted() async throws {
        let (a, b, c, _) = try await phones()
        try await greet(a, b)
        let owner = Pairing(vault: c.vault, relay: c.relay), guest = Pairing(vault: b.vault, relay: b.relay)
        let url = try await owner.issueLink(now: now)
        try await guest.request(guest.previewLink(url, now: now), name: "River")
        try await b.sync()
        try await c.sync()
        let review = try await c.state().pendingFriendRequests?.values.first?.reviewID
        try await owner.decide(XCTUnwrap(review), approve: true)
        try await c.sync()
        await mail.fail("beforeStore")
        do { try await b.sync(); XCTFail("Expected a lost answer") } catch URLError.timedOut {}
        try await b.vault.transaction { state in
            state.storyPeers = [a.id, c.id]
            XCTAssertTrue(state.awaitsFriendConfirmation(c.id))
        }
        var shown = try await audience(b)
        XCTAssertEqual(shown, 1)
        let first = try await post(b)
        XCTAssertEqual(first.recipients?.count, shown)
        try await drain(b)
        shown = try await audience(b)
        XCTAssertEqual(shown, 2)
        let second = try await post(b)
        XCTAssertEqual(second.recipients?.count, shown)
    }

    /// B and C compared numbers at the same moment and wrote nothing for 31 days. One of the two never got an answer.
    func testAFriendWhoNeverAnsweredGetsANewSessionWithTheNextSync() async throws {
        let (a, b, c, _) = try await phones()
        try await greet(a, b, c)
        for (phone, peer) in [(b, c), (c, b)] {
            let pairing = Pairing(vault: phone.vault, relay: phone.relay)
            try await pairing.addFriend(peer.card, name: nil)
            try await pairing.verify(peer.card, proof: .number(pairing.fingerprint(for: peer.card).number))
        }
        for phone in [b, c, b, c] { try await drain(phone) }
        try await b.vault.crossSessions(with: c.vault, 31 * 86_400)
        let isWaiting = try await b.vault.inspect { [now] state, _ in !state.records.canSeal(for: c.id, now: now) }
        let (phone, friend) = isWaiting ? (b, c) : (c, b)
        let other = try await friend.state()
        XCTAssertTrue(other.records.canSeal(for: phone.id, now: now), "Only one of them waits")
        var state = try await phone.state()
        XCTAssertEqual(state.contacts[friend.id]?.canSend, true)
        XCTAssertFalse(state.records.canSeal(for: friend.id, now: now))
        var counted = try await audience(phone)
        XCTAssertEqual(counted, 1, "Only A")

        let before = await mail.groups.bundles.claims.count
        for _ in 1...2 { try await phone.sync() }
        let asked = try await mail.groups.bundles.asked(since: before)
        XCTAssertEqual(asked, [false])
        counted = try await audience(phone)
        XCTAssertEqual(counted, 2)
        let photo = try PhotoCodec.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 1, height: 1))
        _ = try await phone.exchange.sendText("Long time", to: friend.id, expectedPolicy: .initial)
        _ = try await phone.exchange.send(photo, to: friend.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        let story = try await post(phone)
        let group = try await phone.service.create(title: "Us", peers: [friend.id, a.id])
        for next in [phone, friend] { try await drain(next) }
        state = try await friend.state()
        XCTAssertEqual(state.history.values.filter { $0.content == .text("Long time") }.count, 1)
        XCTAssertEqual(state.inbox.map(\.snap.senderID), [phone.id])
        XCTAssertNotNil(state.stories.values.first { $0.message == story.message })
        XCTAssertNotNil(state.groups[group])
    }

    func testWhoeverWasLeftOutStaysSoAfterTheyAreRemovedAndAddedAgain() async throws {
        let (a, b, c, d) = try await phones()
        try await a.vault.transaction { state in
            state.storySettings.excluded = [b.id]
            let contact = try XCTUnwrap(state.contacts[b.id])
            try state.removeFriend(b.card, now: 0)
            XCTAssertNil(state.contacts[b.id].flatMap(state.storyAccess))
            state.contacts[b.id] = Contact(card: contact.card, isFriend: true, localVerified: true, remoteVerified: true)
            XCTAssertEqual(state.contacts[b.id].flatMap(state.storyAccess), .excluded)
        }
        let posted = try await post(a)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [c.id: .sent, d.id: .sent])
    }

    func testNobodyWithStoriesEndsTheUploadButKeepsYourCopy() async throws {
        let (a, b, c, d) = try await phones()
        for phone in [b, c, d] { await mail.withoutStories(phone.id) }
        let posted = try await post(a)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [:])
        XCTAssertNotNil(state.videoAssets[posted.asset])
        XCTAssertTrue(state.videoOutbox.isEmpty)
        let reserves = await mail.reserves
        XCTAssertTrue(reserves.isEmpty)
    }

    func testAFriendLostDuringTheUploadIsLeftOutOfTheCommit() async throws {
        let (a, b, c, d) = try await phones()
        let posted = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        try await a.syncPart()
        var state = try await a.state()
        XCTAssertNotNil(state.videoOutbox[posted.asset]?.uploadID)
        try await a.vault.transaction { state in
            try state.removeFriend(b.card, now: 0)
            state.contacts[c.id]?.changed = true
        }
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [d.id: .sent])
        let commits = await mail.commits
        let commit = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(commits.last)) as? [String: Any])
        XCTAssertEqual((commit["deliveries"] as? [[String: Any]])?.map { $0["recipient"] as? String }, [d.id.relayID])
        try await drain(b)
        let lost = try await b.state()
        XCTAssertTrue(lost.stories.isEmpty)
    }

    func testLosingEveryFriendCancelsTheUpload() async throws {
        let (a, b, c, d) = try await phones()
        let posted = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        try await a.syncPart()
        try await a.vault.transaction { state in
            for phone in [b, c, d] { try state.removeFriend(phone.card, now: 0) }
        }
        try await drain(a)
        let (commits, cancelled) = await (mail.commits, mail.cancellations)
        XCTAssertTrue(commits.isEmpty)
        XCTAssertEqual(cancelled.count, 1)
        let state = try await a.state()
        XCTAssertNotNil(state.stories[posted.asset])
        XCTAssertTrue(state.videoOutbox.isEmpty)
    }

    func testLostRepliesNeverPostTwice() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a)
        for (index, fault) in ["reserve", "part", "commit"].enumerated() {
            await mail.fail(fault)
            do {
                try await drain(a, now: Date() + Double(index * 120))
                XCTFail("Expected to lose \(fault)")
            } catch URLError.timedOut {}
        }
        try await drain(a, now: Date() + 600)
        let commits = await mail.commits
        XCTAssertEqual(Set(commits).count, 1, "Every commit is the same")
        try await drain(b)
        let state = try await b.state()
        XCTAssertEqual(state.stories.count, 1)
    }

    func testFullInboxGetsItLaterAndNobodyElseTwice() async throws {
        let (a, b, c, _) = try await phones()
        let start = Date()
        await mail.refuse(b.id, with: 429)
        let posted = try await post(a, now: start)
        try await drain(a, now: start)
        try await drain(c, now: start)
        var state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients?[b.id], .queued)
        XCTAssertEqual(state.stories[posted.asset]?.recipients?[c.id], .sent)
        await mail.refuse(b.id, with: nil)
        try await drain(a, now: start + 60)
        var commits = await mail.commits
        XCTAssertEqual(commits.count, 1, "Nobody waits for it, so it isn't tried all the time")
        try await drain(a, now: start + 400)
        commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        try await drain(b, now: start + 400)
        try await drain(c, now: start + 400)
        let (left, right) = try await (b.state(), c.state())
        XCTAssertEqual(left.stories.count, 1)
        XCTAssertEqual(right.stories.count, 1)
        state = try await a.state()
        XCTAssertTrue(state.videoOutbox.isEmpty)
    }

    func testEverythingGoesAfterADay() async throws {
        let (a, b, _, _) = try await phones()
        try await post(a)
        try await post(a, clip)
        for phone in [a, b] { try await drain(phone) }
        for phone in [a, b] {
            let next = try await phone.vault.transaction { $0.sweepPhotos(at: Date()) }
            XCTAssertLessThanOrEqual(try XCTUnwrap(next).timeIntervalSinceNow, 86_400)
            _ = try await phone.vault.transaction { $0.sweepPhotos(at: Date() + 86_401) }
            let state = try await phone.state()
            XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty && state.videoDownloads.isEmpty)
            XCTAssertEqual(try files(phone), [])
        }
    }

    func testRemovingAFriendRemovesEachOthersStoriesHere() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        let (mine, _) = try await (post(a), post(b))
        try await post(b, clip)
        for _ in 0..<2 { for phone in [a, b] { try await drain(phone) } }
        var state = try await a.state()
        XCTAssertEqual(state.stories.values.filter { $0.author == b.id }.count, 2)
        XCTAssertEqual(state.stories[mine.asset]?.recipients?[b.id], .sent)
        try await a.vault.transaction { try $0.removeFriend(b.card, now: 0) }
        state = try await a.state()
        XCTAssertEqual(Array(state.stories.keys), [mine.asset])
        XCTAssertNil(state.stories[mine.asset]?.recipients?[b.id])
        XCTAssertEqual(try files(a), [mine.asset.uuidString])
        // The relay's copies are finished with, and nothing comes back.
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories.count, 1)
        let left = await mail.waiting(for: a.id)
        XCTAssertEqual(left, 0)
    }

    func testANewAccountStartsWithoutStories() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        try await post(b)
        try await drain(b)
        try await drain(a)
        try await post(a)
        try await a.vault.transaction { state in
            let old = try XCTUnwrap(state.account)
            state.account = Account(card: Card(id: UUID(), identityKey: old.card.identityKey), credential: Data([2]), pending: [])
        }
        let state = try await a.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty && state.videoOutbox.isEmpty)
        XCTAssertEqual(try files(a), [])
    }

    func testAnUnopenedStoryDoesNotHoldBackAReaction() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        try await post(b, clip)
        try await drain(b)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.videoInbox.count, 1)
        // One for something this phone never had.
        let reference = ItemReference(author: b.id, message: UUID())
        let event = ChatEvent(deliveryID: UUID(), issuedAt: 0, expiresAt: Int64(Date().timeIntervalSince1970 * 1000) + 60_000,
                              sender: b.id, recipient: a.id, groupID: nil, kind: .reaction(reference, Reaction(emoji: "❤️", revision: 1)))
        try await a.vault.transaction { state in
            let generation = try XCTUnwrap(state.contacts[b.id]?.suspensionGeneration)
            state.heldEvents = ["x": HeldEvent(event: event, generation: generation)]
        }
        try await drain(a)
        let after = try await a.state()
        XCTAssertEqual(after.heldEvents?.count ?? 0, 0)
    }
}

// What friends do with a story, and taking it back.
extension StoryExchangeTests {
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Posts it and brings it to these friends.
    private func shared(_ a: GroupPhone, with friends: [GroupPhone], _ media: StoryMedia = .photo) async throws -> Story {
        let story = try await post(a, media)
        try await drain(a)
        for phone in friends { try await drain(phone) }
        return story
    }

    func testViewAndHeartArriveTogetherAndOnlyOnce() async throws {
        let (a, b, _, _) = try await phones()
        let first = try await shared(a, with: [b]), second = try await shared(a, with: [b])
        let time = now
        try await b.vault.transaction { state in
            state.noteStorySeen(first.reference, now: time)
            state.noteStorySeen(first.reference, now: time + 5_000)
            state.noteStorySeen(second.reference, now: time + 6_000)
            XCTAssertTrue(state.setStoryHeart(true, on: first.reference, now: time + 7_000))
            XCTAssertEqual(state.pendingEvents?.count, 1)
        }
        try await drain(b)
        let sent = await mail.waiting(for: a.id)
        XCTAssertEqual(sent, 1, "One delivery for all of it")
        try await drain(a)
        var state = try await a.state()
        XCTAssertEqual(state.stories[first.asset]?.responses?[b.id],
                       StoryResponse(message: first.message, watchedAt: time, hearted: true, revision: 2))
        XCTAssertEqual(state.stories[second.asset]?.responses?[b.id]?.hearted, false)
        XCTAssertEqual(state.viewers(of: try XCTUnwrap(state.stories[first.asset])).map(\.hearted), [true])
        // Taking the heart back keeps the view.
        try await b.vault.transaction { _ = $0.setStoryHeart(false, on: first.reference, now: time + 9_000) }
        try await drain(b)
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories[first.asset]?.responses?[b.id]?.watchedAt, time)
        XCTAssertEqual(state.stories[first.asset]?.responses?[b.id]?.hearted, false)
        XCTAssertTrue(state.history.isEmpty)
    }

    func testAnOlderAnswerChangesNothing() async throws {
        let (a, b, _, d) = try await phones()
        try await a.vault.transaction { $0.storySettings.excluded = [d.id] }
        let story = try await shared(a, with: [b])
        let time = now
        try await a.vault.transaction { state in
            func answer(_ revision: UInt64, _ hearted: Bool, from peer: UUID, at watched: Int64? = nil) {
                state.acceptStoryResponses([StoryResponse(message: story.message, watchedAt: watched, hearted: hearted,
                                                          revision: revision)], from: peer, now: time)
            }
            answer(3, true, from: b.id, at: time + 900_000_000)
            answer(2, false, from: b.id)
            answer(3, false, from: b.id)
            XCTAssertEqual(state.stories[story.asset]?.responses?[b.id]?.hearted, true)
            XCTAssertEqual(state.stories[story.asset]?.responses?[b.id]?.watchedAt, max(time, story.issuedAt), "Their clock is wrong")
            // Neither someone who was left out nor a stranger can answer.
            answer(1, true, from: d.id)
            answer(1, true, from: UUID())
            XCTAssertEqual(state.stories[story.asset]?.responses?.count, 1)
        }
    }

    func testHiddenViewsSendOnlyAHeart() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await shared(a, with: [b])
        let time = now
        try await b.vault.transaction { state in
            state.storySettings.hidesViews = true
            state.noteStorySeen(story.reference, now: time)
            XCTAssertNil(state.pendingEvents?.values.first)
            XCTAssertNotNil(state.story(story.reference)?.seenAt, "It isn't new any more")
            _ = state.setStoryHeart(true, on: story.reference, now: time)
        }
        try await drain(b)
        try await drain(a)
        let state = try await a.state()
        let mine = try XCTUnwrap(state.stories[story.asset])
        XCTAssertEqual(mine.responses?[b.id], StoryResponse(message: story.message, watchedAt: nil, hearted: true, revision: 1))
        XCTAssertEqual(state.viewers(of: mine), [Story.Viewer(peer: b.id, watched: nil, hearted: true)])
        // Whoever hides their views doesn't see others' either.
        try await a.vault.transaction { state in
            state.acceptStoryResponses([StoryResponse(message: story.message, watchedAt: time, revision: 5)], from: b.id, now: time)
            XCTAssertEqual(state.viewers(of: state.stories[story.asset]!).count, 1)
            state.storySettings.hidesViews = true
            XCTAssertTrue(state.viewers(of: state.stories[story.asset]!).isEmpty)
        }
    }

    func testDeletingTakesItBackFromEveryone() async throws {
        let (a, b, c, _) = try await phones()
        let photo = try await shared(a, with: [b])
        let video = try await shared(a, with: [b], clip)
        let time = now
        try await a.vault.transaction { state in
            state.deleteStory(photo.reference, now: time)
            state.deleteStory(video.reference, now: time)
            XCTAssertEqual(state.pendingEvents?.count, 3, "One for each friend")
        }
        var state = try await a.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty)
        XCTAssertEqual(try files(a), [])
        try await drain(a)
        for phone in [b, c] {
            // The second one meets the stories and their deletion at once.
            try await drain(phone)
            try await drain(phone)
            state = try await phone.state()
            XCTAssertTrue(state.stories.isEmpty && state.videoAssets.isEmpty && state.videoInbox.isEmpty)
            XCTAssertEqual(try files(phone), [])
        }
        let left = await mail.waiting(for: b.id, c.id)
        XCTAssertEqual(left, 0, "The relay's copies are finished with")
    }

    func testACopyAfterItsDeletionNeverAppears() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await post(a)
        try await drain(a)
        let time = now
        try await b.vault.transaction { $0.acceptStoryDeletion([story.message], from: a.id, now: time) }
        try await drain(b)
        let state = try await b.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
        // Someone else can't delete it.
        let other = try await shared(a, with: [b])
        try await b.vault.transaction { state in
            state.acceptStoryDeletion([other.message], from: UUID(), now: time)
            XCTAssertNotNil(state.story(other.reference))
        }
    }

    func testDeletingBeforeTheUploadTellsNobody() async throws {
        let (a, _, _, _) = try await phones()
        let story = try await post(a)
        let time = now
        try await a.vault.transaction { $0.deleteStory(story.reference, now: time) }
        try await drain(a)
        let state = try await a.state()
        XCTAssertTrue(state.stories.isEmpty && state.videoOutbox.isEmpty && (state.pendingEvents ?? [:]).isEmpty)
        let reserves = await mail.reserves
        XCTAssertTrue(reserves.isEmpty)
    }

    func testAReplyIsAMessageThatKnowsItsStory() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await shared(a, with: [b])
        _ = try await b.exchange.sendText("Save me a pancake", to: a.id, reply: story.reference, story: true, expectedPolicy: .initial)
        try await drain(b)
        try await drain(a)
        for phone in [a, b] {
            let state = try await phone.state()
            let item = try XCTUnwrap(state.history.values.first)
            XCTAssertEqual(item.content, .text("Save me a pancake"))
            XCTAssertEqual(item.reply, story.reference)
            XCTAssertEqual(item.answersStory, true)
        }
    }
}

/// Collects what a @Sendable closure hears.
private final class Parts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    var all: [Double] { lock.withLock { values } }
    func add(_ value: Double) { lock.withLock { values.append(value) } }
}

// Who still gets it, and what goes first.
extension StoryExchangeTests {
    private func recipients(_ commit: Data?) throws -> [String] {
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(commit)) as? [String: Any]
        return try XCTUnwrap(body?["deliveries"] as? [[String: Any]]).compactMap { $0["recipient"] as? String }
    }

    private func film(_ phone: GroupPhone, to peer: UUID) async throws -> UUID {
        let sealed = try VideoParts.seal(Data(repeating: 9, count: VideoManifest.clearPartSize + 10),
                                         in: phone.vault.videoFiles.staging, id: UUID())
        return try await phone.exchange.sendVideo(
            sealed, draft: VideoMetadata(quality: .hd30, durationMS: 2_345, hasAudio: true), to: .direct(peer),
            playback: .once, retention: .replay, expectedPolicy: .initial, audience: nil)
    }

    func testAFriendRemovedAfterTheCommitGetsNoRepeat() async throws {
        let (a, b, c, d) = try await phones()
        let start = Date()
        for phone in [b, c, d] { await mail.refuse(phone.id, with: 429) }
        let posted = try await post(a, now: start)
        try await drain(a, now: start)
        try await a.vault.transaction { state in
            try state.removeFriend(b.card, now: 0)
            state.contacts[c.id]?.changed = true
        }
        for phone in [b, c, d] { await mail.refuse(phone.id, with: nil) }
        try await drain(a, now: start + 400)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(Set(try recipients(commits.first)), Set([b, c, d].map(\.id.relayID)))
        XCTAssertEqual(try recipients(commits.last), [d.id.relayID])
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [c.id: .failed, d.id: .sent])
        XCTAssertTrue(state.videoOutbox.isEmpty)
        for phone in [b, c] {
            let waiting = await mail.waiting(for: phone.id)
            XCTAssertEqual(waiting, 0)
        }
    }

    /// The relay has the others' copies. Sending them again would cost up to fifty packets each time.
    func testOnceAdmittedOnlyThoseWhoStillWaitAreSentAgain() async throws {
        let (a, b, c, d) = try await phones()
        let start = Date()
        for phone in [b, c] { await mail.refuse(phone.id, with: 429) }
        let posted = try await post(a, now: start)
        try await drain(a, now: start)
        await mail.refuse(c.id, with: nil)
        try await drain(a, now: start + 400)
        await mail.refuse(b.id, with: nil)
        await mail.fail("lostCommit")
        do {
            try await drain(a, now: start + 800)
            XCTFail("Expected to lose the commit")
        } catch URLError.timedOut {}
        try await drain(a, now: start + 1_200)
        let commits = try await mail.commits.map { Set(try recipients($0)) }
        XCTAssertEqual(commits, [[b, c, d], [b, c], [b], [b]].map { Set($0.map(\.id.relayID)) })
        let state = try await a.state()
        XCTAssertEqual(state.stories[posted.asset]?.recipients, [b.id: .sent, c.id: .sent, d.id: .sent])
        XCTAssertTrue(state.videoOutbox.isEmpty)
        for phone in [b, c, d] {
            let waiting = await mail.waiting(for: phone.id)
            XCTAssertEqual(waiting, 1)
        }
    }

    func testAFriendRemovedAfterALostCommitGetsNoRepeat() async throws {
        let (a, b, c, d) = try await phones()
        let start = Date()
        await mail.fail("lostCommit")
        try await post(a, now: start)
        do {
            try await drain(a, now: start)
            XCTFail("Expected to lose the commit")
        } catch URLError.timedOut {}
        try await a.vault.transaction { try $0.removeFriend(b.card, now: 0) }
        try await drain(a, now: start + 120)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(Set(try recipients(commits.last)), Set([c, d].map(\.id.relayID)))
    }

    func testLeavingSomeoneOutCountsForAStoryThatStillWaits() async throws {
        let (a, b, c, d) = try await phones()
        await mail.withoutStories(b.id)
        let first = try await post(a)
        // Someone whose Mirage is too old or whose number changed can be left out as well.
        try await a.vault.transaction { state in
            state.contacts[c.id]?.changed = true
            state.storySettings.excluded = [b.id, c.id]
            XCTAssertEqual(state.contacts[b.id].flatMap(state.storyAccess), .excluded)
            XCTAssertEqual(state.contacts[c.id].flatMap(state.storyAccess), .excluded)
            state.contacts[c.id]?.changed = false
        }
        await mail.withStories(b.id)
        try await drain(a)
        var state = try await a.state()
        XCTAssertEqual(state.stories[first.asset]?.recipients, [d.id: .sent])
        // It is uploading already.
        try await a.vault.transaction { $0.storySettings.excluded = [] }
        let second = try await post(a, clip, Data(repeating: 9, count: VideoManifest.clearPartSize + 10))
        try await a.syncPart()
        try await a.vault.transaction { $0.storySettings.excluded = [d.id] }
        try await drain(a)
        state = try await a.state()
        XCTAssertEqual(state.stories[second.asset]?.recipients, [b.id: .sent, c.id: .sent])
    }

    func testVideosForChatsGoBeforeStories() async throws {
        let (a, b, _, _) = try await phones()
        try await greet(a, b)
        try await post(a)
        try await post(a)
        _ = try await film(a, to: b.id)
        try await drain(a)
        let reserved = await mail.reserves.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(reserved.map { $0.contains("\"story\"") }, [false, true, true])

        _ = try await film(b, to: a.id)
        var steps = 0
        while try await b.syncPart() {
            steps += 1
            XCTAssertLessThan(steps, 12)
            let state = try await b.state()
            guard state.stories.keys.contains(where: { state.videoAssets[$0] != nil }) else { continue }
            XCTAssertTrue(state.videoOutbox.isEmpty, "Their own video waits for a story")
            XCTAssertFalse(state.videoInbox.values.contains { $0.descriptor != nil }, "A video for them waits for a story")
        }
        let state = try await b.state()
        XCTAssertEqual(state.stories.count, 2)
        XCTAssertTrue(state.stories.keys.allSatisfy { state.videoAssets[$0] != nil })
        XCTAssertTrue(state.videoOutbox.isEmpty && state.videoInbox.isEmpty)
    }

    func testALostAcknowledgementDoesNotHideWhatIsHere() async throws {
        let (a, b, _, _) = try await phones()
        let story = try await shared(a, with: [b], clip)
        await mail.fail("ack")
        try await b.exchange.loadStory(story.reference)
        let state = try await b.state()
        XCTAssertNotNil(state.story(story.reference).flatMap { state.videoAssets[$0.asset] })
        try await drain(b)
        let waiting = await mail.waiting(for: b.id)
        XCTAssertEqual(waiting, 0)
    }

    func testHidingViewsHoldsBackThoseThatStillWait() async throws {
        let (a, b, _, _) = try await phones()
        let seen = try await shared(a, with: [b]), liked = try await shared(a, with: [b])
        let time = now
        try await b.vault.transaction { state in
            state.noteStorySeen(seen.reference, now: time)
            state.noteStorySeen(liked.reference, now: time)
            _ = state.setStoryHeart(true, on: liked.reference, now: time)
            state.changeStorySettings { $0.hidesViews = true }
        }
        try await drain(b)
        try await drain(a)
        let state = try await a.state()
        XCTAssertNil(state.stories[seen.asset]?.responses?[b.id])
        XCTAssertEqual(state.stories[liked.asset]?.responses?[b.id],
                       StoryResponse(message: liked.message, watchedAt: nil, hearted: true, revision: 3))
        // Alone, a view that was hidden in time leaves nothing to send.
        let third = try await shared(a, with: [b])
        try await b.vault.transaction { state in
            state.changeStorySettings { $0.hidesViews = false }
            state.noteStorySeen(third.reference, now: time)
            state.changeStorySettings { $0.hidesViews = true }
            XCTAssertEqual(state.pendingEvents?.count ?? 0, 0)
            XCTAssertNil(state.story(third.reference)?.response)
        }
    }
}
