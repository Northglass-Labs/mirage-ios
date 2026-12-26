@preconcurrency import AVFoundation
import Synchronization
import XCTest
@testable import Mirage

@MainActor
final class VideoReviewTests: XCTestCase {
    private let namespace = UUID()

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func review(_ scenario: SyntheticScenario = .capture, quality: VideoQuality = .hd60,
                        capacity: @escaping VideoFiles.Capacity = VideoFiles.capacity) async throws -> (Session, VideoReview) {
        let session = try await scenario.session(namespace: namespace, capacity: capacity)
        session.active = true
        await session.refresh()
        return (session, try await record(quality, in: session))
    }

    private func record(_ quality: VideoQuality, in session: Session) async throws -> VideoReview {
        let draft = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: quality, audio: true)
        session.finishCapture(draft, generation: session.camera.generation)
        return try XCTUnwrap(session.videoReview)
    }

    private func send(_ review: VideoReview, in session: Session) async throws {
        let peer = try XCTUnwrap(session.inbox.friends.first)
        await session.sendVideo(playback: review.playback, retention: .saved, to: .direct(peer.id),
                                audience: nil, policy: peer.policy)
    }

    func testOnlyPortraitPicturesFillTheScreen() {
        for size in [CGSize(width: 2160, height: 3840), CGSize(width: 1080, height: 1920)] {
            XCTAssertEqual(VideoFraming.gravity(for: size), .resizeAspectFill)
        }
        for size in [CGSize(width: 3840, height: 2160), CGSize(width: 1080, height: 1080), .zero] {
            XCTAssertEqual(VideoFraming.gravity(for: size), .resizeAspect)
        }
    }

    func testReviewFramesTheClipAsItWasHeld() async throws {
        let files = try Vault(namespace: namespace).videoFiles
        for (angle, gravity) in [(90, .resizeAspectFill), (270, .resizeAspectFill),
                                 (0, .resizeAspect), (180, .resizeAspect)] as [(CGFloat, AVLayerVideoGravity)] {
            let draft = try await SyntheticScenario.movie(files, quality: .hd30, audio: true, angle: angle)
            // Every clip is stored sideways. Only the transform tells them apart.
            let track = try await AVURLAsset(url: draft.url).loadTracks(withMediaType: .video)[0]
            let stored = try await track.load(.naturalSize)
            XCTAssertEqual(stored, CGSize(width: 1920, height: 1080))
            let muted = try await draft.mutedCopy()
            for clip in [draft, muted] {
                let review = VideoReview(clip, access: nil)
                XCTAssertNil(review.layer.player)
                XCTAssertEqual(review.layer.videoGravity, gravity, "Before the first frame at \(angle)")
                _ = try await playing(review)
                XCTAssertEqual(review.layer.videoGravity, gravity, "\(angle)")
                review.discard()
            }
        }
    }

    func testMuteRemovesAudioAndSendsWithDefaultLoop() async throws {
        let (session, review) = try await review()
        defer { session.setActive(false) }
        let vault = session.pairing.vault
        let peer = try XCTUnwrap(session.inbox.friends.first)
        let sourceAudio = try await AVURLAsset(url: review.draft.url).loadTracks(withMediaType: .audio)
        XCTAssertEqual(sourceAudio.count, 1)
        review.toggleMute()
        await session.sendVideo(playback: review.playback, retention: .saved, to: .direct(peer.id),
                                audience: nil, policy: peer.policy)
        XCTAssertTrue(session.cameraIdle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.draft.url.path))
        let (id, copy) = try await vault.inspect { state, _ in try XCTUnwrap(state.videos.first) }
        XCTAssertFalse(copy.hasAudio)
        XCTAssertEqual(copy.playback, .loop)
        let video = SealedVideo(manifest: copy.manifest, key: copy.key, assetID: id)
        let loader = try VideoResourceLoader(video: video, root: vault.videoFiles.committed,
                                             read: VideoParts.read, authorized: { true })
        defer { loader.cancel() }
        let tracks = try await loader.makeAsset().load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        let scratch = try FileManager.default.contentsOfDirectory(atPath: vault.videoFiles.scratch.path)
        XCTAssertTrue(scratch.isEmpty)
    }

    func test1080pRequiresBuild7Recipient() async throws {
        let (session, long) = try await review(.videoBuild6, quality: .hd30)
        defer { session.setActive(false) }
        try await send(long, in: session)
        XCTAssertEqual(long.capabilityError, .updateRequired)
        XCTAssertTrue(session.videoReview === long)
        XCTAssertTrue(FileManager.default.fileExists(atPath: long.draft.url.path))
        session.discardReview()

        let ultra = try await record(.uhd30, in: session)
        try await send(ultra, in: session)
        XCTAssertNil(ultra.capabilityError)
        XCTAssertNil(session.videoReview)
        let sent = try await session.pairing.vault.inspect { state, _ in state.videoOutbox.count }
        XCTAssertEqual(sent, 1)
    }

    func testTextNeedsBuild7AndClearedTextDoesNot() async throws {
        let (session, review) = try await review(.videoBuild6, quality: .uhd30)
        defer { session.setActive(false) }
        session.captionDraft.type("Hello")
        XCTAssertEqual(session.videoMetadata?.capability, .build7)
        try await send(review, in: session)
        XCTAssertEqual(review.capabilityError, .updateRequired)
        XCTAssertTrue(session.videoReview === review)
        XCTAssertEqual(session.captionDraft.text, "Hello")
        session.captionDraft.type("")
        session.captionDraft.finish()
        XCTAssertEqual(session.videoMetadata?.capability, .video)
        review.capabilityError = nil // The review checks again when the text changes what it needs.
        try await send(review, in: session)
        XCTAssertNil(session.videoReview)
        let (sent, needs) = try await session.pairing.vault.inspect { state, _ in
            (try XCTUnwrap(state.videos.values.first), state.videoOutbox.values.map(\.needs))
        }
        XCTAssertNil(sent.caption)
        XCTAssertEqual(needs, [.video])
    }

    func testMutedVideoKeepsItsText() async throws {
        let (session, review) = try await review(quality: .uhd30)
        defer { session.setActive(false) }
        session.captionDraft.type("Hello")
        session.captionDraft.finish()
        review.toggleMute()
        try await send(review, in: session)
        XCTAssertNil(session.videoReview)
        XCTAssertEqual(session.captionDraft, CaptionDraft())
        let sent = try await session.pairing.vault.inspect { state, _ in try XCTUnwrap(state.videos.values.first) }
        XCTAssertFalse(sent.hasAudio)
        XCTAssertEqual(sent.caption, SnapCaption(text: "Hello", y: 0.5))
    }

    func testMutingKeepsRecordedQuality() async throws {
        let (session, review) = try await review(quality: .hd30)
        defer { session.setActive(false) }
        review.toggleMute()
        XCTAssertEqual(review.draft.quality, .hd30)
        try await send(review, in: session)
        XCTAssertNil(session.videoReview)
        let copy = try await session.pairing.vault.inspect { state, _ in try XCTUnwrap(state.videos.values.first) }
        XCTAssertEqual(copy.quality, .hd30)
        XCTAssertFalse(copy.hasAudio)
    }

    private func checkKept(_ review: VideoReview, in session: Session,
                           alert: String? = VideoCaptureError.insufficientSpace.localizedDescription) async throws {
        XCTAssertTrue(session.videoReview === review)
        XCTAssertEqual(session.alert, alert)
        XCTAssertNil(review.submission)
        XCTAssertNotNil(review.layer.player?.currentItem)
        let vault = session.pairing.vault
        let files = try vault.videoFiles
        let scratch = try FileManager.default.contentsOfDirectory(atPath: files.scratch.path)
        XCTAssertEqual(scratch, [review.draft.url.lastPathComponent])
        for folder in [files.staging, files.committed] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        }
        let empty = try await vault.inspect { state, _ in state.videoOutbox.isEmpty && state.history.isEmpty }
        XCTAssertTrue(empty)
        session.alert = nil
    }

    func testNoSpaceToSealKeepsDraft() async throws {
        let space = Mutex(Int64.max)
        let (session, review) = try await review(capacity: { _ in space.withLock { $0 } })
        defer { session.setActive(false) }
        review.start()
        let bytes = try XCTUnwrap(review.draft.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        space.withLock { $0 = Int64(bytes) }
        try await send(review, in: session)
        try await checkKept(review, in: session)

        // Enough for the sealed copy, but not for a muted one as well.
        review.toggleMute()
        space.withLock { $0 = Int64(bytes + 10_000_000) }
        try await send(review, in: session)
        try await checkKept(review, in: session, alert:
            "Insufficient space to remove the sound. Unmute to send this video with sound, or free up storage and try again.")

        review.toggleMute()
        try await send(review, in: session)
        XCTAssertNil(session.alert)
        XCTAssertNil(session.videoReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.draft.url.path))
    }

    func testSpaceRunningOutWhileSealingKeepsDraft() async throws {
        // Room disappears once the sealed copy is in place, before the vault can record it.
        let (session, review) = try await review(capacity: { root in
            let sealed = try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "committed").path)
            return sealed?.isEmpty == false ? 0 : .max
        })
        defer { session.setActive(false) }
        review.start()
        for _ in 0..<2 {
            try await send(review, in: session)
            try await checkKept(review, in: session)
            review.toggleMute()
        }
    }

    /// Fails once the sealed copy is in place, before the vault can record it.
    private func failingReview(_ failure: @escaping @Sendable () -> Error?) async throws -> (Session, VideoReview) {
        try await review(capacity: { root in
            let sealed = try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "committed").path)
            if sealed?.isEmpty == false, let error = failure() { throw error }
            return .max
        })
    }

    func testAnyOtherFailureKeepsDraftAndSendsOnce() async throws {
        let failure = Mutex<Error?>(nil)
        let (session, review) = try await failingReview { failure.withLock { $0 } }
        defer { session.setActive(false) }
        review.start()
        for error in [POSIXError(.ENOSPC), VideoCaptureError.invalid, CocoaError(.fileWriteUnknown)] as [Error] {
            failure.withLock { $0 = error }
            try await send(review, in: session)
            try await checkKept(review, in: session, alert: "Couldn’t queue the video. Check storage and try again.")
            guard session.videoReview === review else { return }
            _ = try await playing(review)
            review.toggleMute()
        }
        failure.withLock { $0 = nil }
        try await send(review, in: session)
        XCTAssertNil(session.alert)
        XCTAssertNil(session.videoReview)
        try await send(review, in: session)
        let sent = try await session.pairing.vault.inspect { state, _ in state.videoOutbox.count }
        XCTAssertEqual(sent, 1)
    }

    func testRevokedSendDiscardsDraft() async throws {
        let failure = Mutex<Error?>(nil)
        let (session, first) = try await failingReview { failure.withLock { $0 } }
        defer { session.setActive(false) }
        var review = first
        for error in [VideoTransfer.Failure.unsupported, Exchange.Failure.policyChanged, GroupService.Failure.conflict,
                      Pairing.Failure.identityChanged, CancellationError()] as [Error] {
            failure.withLock { $0 = error }
            try await send(review, in: session)
            XCTAssertNil(session.videoReview, "\(error)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: review.draft.url.path))
            review = try await record(.hd60, in: session)
        }
    }

    func testRecordingTimePassesNineMinutes() {
        for (seconds, text) in [(0, "0:00"), (59, "0:59"), (61, "1:01"), (599, "9:59"), (754, "12:34"), (7_199, "119:59")] {
            XCTAssertEqual(VideoElapsed.text(seconds), text)
        }
    }

    func testLeavingTheCameraReleasesPressAndCallbacks() async throws {
        let session = try await SyntheticScenario.capture.session(namespace: namespace)
        session.active = true
        defer { session.setActive(false) }
        session.captureID = UUID()
        session.camera.onVideoLimit = { XCTFail("Discarded capture resumed") }
        session.camera.onVideoInterruption = { _ in XCTFail("Discarded capture alerted") }
        session.camera.onVideoStatus = { _ in XCTFail("Discarded capture reported") }
        XCTAssertFalse(session.cameraIdle)
        session.page = .chats
        XCTAssertTrue(session.cameraIdle)
        XCTAssertNil(session.camera.onVideoLimit)
        XCTAssertNil(session.camera.onVideoInterruption)
        XCTAssertNil(session.camera.onVideoStatus)
    }

    func testReleasingPreviewStopsRetainedAudio() async throws {
        let session = try await SyntheticScenario.capture.session(namespace: namespace)
        let draft = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd60, audio: true)
        var review: VideoReview? = VideoReview(draft, access: nil)
        let player = try await playing(try XCTUnwrap(review))
        let layer = try XCTUnwrap(review?.layer)
        review = nil
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(player.currentItem)
        XCTAssertNil(layer.player)
    }

    private func playing(_ review: VideoReview) async throws -> AVPlayer {
        review.playback = .loop
        review.start()
        let output = try XCTUnwrap(review.layer.player)
        let end = ContinuousClock.now + .seconds(5)
        while output.timeControlStatus != .playing, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(output.timeControlStatus, .playing)
        XCTAssertFalse(output.isMuted)
        XCTAssertFalse(output.allowsExternalPlayback)
        XCTAssertEqual(output.audiovisualBackgroundPlaybackPolicy, .pauses)
        return output
    }

    func testInactiveSilencesTheDraftAndLockDestroysIt() async throws {
        let (session, review) = try await review()
        let player = try await playing(review)
        session.setActive(false)
        XCTAssertTrue(player.isMuted)
        XCTAssertNil(review.layer.player)
        XCTAssertTrue(session.videoReview === review)
        session.leave()
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(player.currentItem)
        XCTAssertNil(review.layer.player)
        XCTAssertNil(session.videoReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.draft.url.path))
    }

    func testDirectReplyFallsSilentOnRevocationBeforeRefresh() async throws {
        let session = try await SyntheticScenario.capture.session(namespace: namespace)
        session.active = true
        defer { session.setActive(false) }
        await session.refresh()
        let peer = try XCTUnwrap(session.inbox.friends.first).id
        session.path = [.conversation(peer)]
        await session.refresh()
        session.capture(for: peer)
        let vault = session.pairing.vault
        let draft = try await SyntheticScenario.movie(vault.videoFiles, quality: .hd60, audio: true)
        session.finishCapture(draft, generation: session.camera.generation)
        let review = try XCTUnwrap(session.videoReview)
        let player = try await playing(review)
        try await vault.transaction { state in state.suspend(peer) }
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.rate, 0)
        await session.refresh()
        XCTAssertNil(session.videoReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.url.path))
    }

    func testRevokedDirectSelectionNeedsFreshReviewAfterReverification() async throws {
        let (session, review) = try await review()
        defer { session.setActive(false) }
        let peer = try XCTUnwrap(session.inbox.friends.first).id
        let vault = session.pairing.vault
        let before = await vault.viewingAccess(for: peer)
        review.bind(before)
        try await vault.transaction { state in state.contacts[peer]?.remoteVerified = false }
        try await vault.transaction { state in state.contacts[peer]?.remoteVerified = true }
        XCTAssertFalse(before.isValid)
        await session.refresh()
        XCTAssertTrue(session.friend(peer)?.verified == true)
        await session.sendVideo(playback: .once, retention: .replay, to: .direct(peer), audience: nil, policy: nil)
        XCTAssertTrue(review === session.videoReview)
        let empty = try await vault.inspect { state, _ in state.history.isEmpty }
        XCTAssertTrue(empty)
    }

    func testConfirmedNewAudienceRestoresPausedPreviewOnly() async throws {
        let session = try await SyntheticScenario.groupChanging.session(namespace: namespace)
        session.active = true
        defer { session.setActive(false) }
        _ = try await session.groups.refreshGroups()
        await session.refresh()
        let group = try XCTUnwrap(session.inbox.groups.first).id
        session.path = [.conversation(.group(group))]
        await session.refresh()
        session.capture(for: .group(group))
        let draft = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd60, audio: true)
        session.finishCapture(draft, generation: session.camera.generation)
        let review = try XCTUnwrap(session.videoReview)
        let original = try await playing(review)
        _ = try await session.groups.refreshGroups()
        await session.refresh()
        XCTAssertTrue(original.isMuted)
        XCTAssertEqual(original.rate, 0)
        XCTAssertNil(review.layer.player)
        let current = try XCTUnwrap(session.destination(for: group))
        XCTAssertEqual(current.recipients.count, 1)
        session.photoReview = current
        let restored = try XCTUnwrap(review.layer.player)
        XCTAssertFalse(original === restored)
        XCTAssertEqual(restored.rate, 0)
        XCTAssertNotNil(restored.currentItem)
        XCTAssertFalse(review.playing)
    }

    func testRouteLossSilencesDraftBeforeMainActorCleanup() async throws {
        let (session, review) = try await review()
        defer { session.setActive(false) }
        let player = try await playing(review)
        let posted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionRouteChangeReasonKey:
                    AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            posted.signal()
        }
        XCTAssertEqual(posted.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.rate, 0)
        let end = ContinuousClock.now + .seconds(2)
        while player.currentItem != nil, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(player.currentItem)
        XCTAssertNil(review.layer.player)
    }

    func testStalePolicyAndCameraGenerationCannotSend() async throws {
        let (session, review) = try await review()
        defer { session.setActive(false) }
        let peer = try XCTUnwrap(session.inbox.friends.first)
        let wrong = ChatPolicy(duration: .fiveMinutes, revision: 1, author: peer.id)
        await session.sendVideo(playback: .once, retention: .saved, to: .direct(peer.id),
                                audience: nil, policy: wrong)
        XCTAssertTrue(session.videoReview === review)
        let vault = session.pairing.vault
        let empty = try await vault.inspect { state, _ in state.videoOutbox.isEmpty }
        XCTAssertTrue(empty)
        let generation = session.camera.generation
        session.page = .chats
        session.page = .camera
        let late = try await SyntheticScenario.movie(vault.videoFiles, quality: .hd60, audio: false)
        session.finishCapture(late, generation: generation)
        XCTAssertNil(session.videoReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.url.path))
    }
}
