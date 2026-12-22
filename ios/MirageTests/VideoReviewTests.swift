@preconcurrency import AVFoundation
import XCTest
@testable import Mirage

@MainActor
final class VideoReviewTests: XCTestCase {
    private let namespace = UUID()

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func review() async throws -> (Session, VideoReview) {
        let session = try await SyntheticScenario.capture.session(namespace: namespace)
        session.active = true
        await session.refresh()
        let draft = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd60, audio: true)
        session.finishCapture(draft, generation: session.camera.generation)
        return (session, try XCTUnwrap(session.videoReview))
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

    func testQualityPersistsWithoutChangingDraft() async throws {
        let (session, review) = try await review()
        let vault = session.pairing.vault
        defer { session.setActive(false) }
        for quality in [VideoQuality.hd60, .uhd30] {
            try await session.setVideoQuality(quality)
            let stored = try await vault.inspect { state, _ in state.videoQuality }
            XCTAssertEqual(stored, quality)
            XCTAssertEqual(review.draft.quality, .hd60)
            XCTAssertFalse(session.cameraIdle)
        }
    }

    func testLeavingTheCameraReleasesPressAndCallbacks() async throws {
        let session = try await SyntheticScenario.capture.session(namespace: namespace)
        session.active = true
        defer { session.setActive(false) }
        session.captureID = UUID()
        session.camera.onVideoLimit = { XCTFail("Discarded capture resumed") }
        session.camera.onVideoInterruption = { _ in XCTFail("Discarded capture alerted") }
        XCTAssertFalse(session.cameraIdle)
        session.page = .chats
        XCTAssertTrue(session.cameraIdle)
        XCTAssertNil(session.camera.onVideoLimit)
        XCTAssertNil(session.camera.onVideoInterruption)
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

    func testLockSilencesAndDestroysDraft() async throws {
        let (session, review) = try await review()
        let player = try await playing(review)
        session.setActive(false)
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
        await session.sendVideo(playback: .once, retention: .once, to: .direct(peer), audience: nil, policy: nil)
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
