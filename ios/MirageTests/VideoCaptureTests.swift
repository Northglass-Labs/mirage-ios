@preconcurrency import AVFoundation
import XCTest
@testable import Mirage

final class VideoCaptureTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var files: VideoFiles { VideoFiles(root: root) { _ in 1 << 30 } }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func testTapAndHoldThreshold() throws {
        var state = VideoCaptureState()
        let tap = try XCTUnwrap(state.press())
        XCTAssertFalse(state.hold(tap, elapsed: .milliseconds(299)))
        XCTAssertEqual(state.release(tap), .photo)
        XCTAssertEqual(state.release(tap), .none)
        let hold = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(hold, elapsed: .milliseconds(300)))
        XCTAssertNil(state.press())
        XCTAssertEqual(state.authorize(hold, microphone: .authorized), .start(audio: true))
        XCTAssertEqual(state.release(hold), .cancel)
        XCTAssertFalse(state.started(hold))
        XCTAssertEqual(state.phase, .idle)
    }

    func testReleaseAtLimitFinishesOnce() throws {
        var state = VideoCaptureState()
        let press = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(press, elapsed: .milliseconds(300)))
        XCTAssertEqual(state.authorize(press, microphone: .authorized), .start(audio: true))
        XCTAssertTrue(state.started(press))
        var completions = 0
        var photoCount = 0
        for action in [state.limit(press), state.release(press), state.limit(press)] {
            if action == .finish { completions += 1 }
            if action == .photo { photoCount += 1 }
        }
        XCTAssertNil(state.press())
        XCTAssertTrue(state.finished(press))
        XCTAssertFalse(state.finished(press))
        if state.release(press) == .photo { photoCount += 1 }
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(photoCount, 0)
    }

    func testRecordingNeedsAFrameEveryQuarterSecond() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd30, audio: false, angle: 90, front: false)
        let before = ContinuousClock.now
        XCTAssertFalse(writer.recent(at: before))
        try writer.appendVideo(frame(0, fps: 30))
        XCTAssertTrue(writer.recent(at: before + .milliseconds(249)))
        XCTAssertFalse(writer.recent(at: .now + .milliseconds(250)))
        writer.cancel()
    }

    func testDeniedMicRequiresSeparateMutedPress() throws {
        var state = VideoCaptureState()
        let first = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(first, elapsed: .seconds(1)))
        XCTAssertEqual(state.authorize(first, microphone: .denied), .offerMuted)
        XCTAssertEqual(state.release(first), .none)
        let second = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(second, elapsed: .seconds(1)))
        XCTAssertEqual(state.authorize(second, microphone: .denied, muted: true), .start(audio: false))
        XCTAssertTrue(state.started(second))
        XCTAssertEqual(state.release(second), .finish)
        XCTAssertEqual(state.limit(second), .none)
        XCTAssertTrue(state.finished(second))
    }

    func testPromptNeverStartsOnReturnAndCannotCancelANewerPress() throws {
        var state = VideoCaptureState()
        let first = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(first, elapsed: .seconds(1)))
        XCTAssertEqual(state.authorize(first, microphone: .notDetermined), .requestMicrophone)
        XCTAssertEqual(state.promptEnded(first, granted: true), .none)
        XCTAssertEqual(state.phase, .idle)
        let interrupted = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(interrupted, elapsed: .seconds(1)))
        XCTAssertEqual(state.authorize(interrupted, microphone: .notDetermined), .requestMicrophone)
        state.cancel(interrupted)
        let current = try XCTUnwrap(state.press())
        XCTAssertEqual(state.promptEnded(interrupted, granted: false), .none)
        XCTAssertFalse(state.started(interrupted))
        XCTAssertEqual(state.release(interrupted), .none)
        XCTAssertEqual(state.release(current), .photo)
    }

    func testInterruptionWhileRecordingOrFinishingInvalidatesAllCallbacks() throws {
        for finishing in [true, false] {
            var state = VideoCaptureState()
            let old = try XCTUnwrap(state.press())
            XCTAssertTrue(state.hold(old, elapsed: .seconds(1)))
            XCTAssertEqual(state.authorize(old, microphone: .authorized), .start(audio: true))
            XCTAssertTrue(state.started(old))
            if finishing { XCTAssertEqual(state.release(old), .finish) }
            state.cancel(old)
            XCTAssertEqual(state.phase, .idle)
            XCTAssertNotNil(state.press())
            XCTAssertFalse(state.finished(old))
            XCTAssertEqual(state.limit(old), .none)
            XCTAssertEqual(state.release(old), .none)
        }
    }

    private func recording(_ state: inout VideoCaptureState) throws -> UUID {
        let id = try XCTUnwrap(state.press())
        XCTAssertTrue(state.hold(id, elapsed: .seconds(1)))
        XCTAssertEqual(state.authorize(id, microphone: .authorized), .start(audio: true))
        XCTAssertTrue(state.started(id))
        return id
    }

    func testLockNeedsARecordingAndLeavesTheNextPressToEndIt() throws {
        var state = VideoCaptureState()
        XCTAssertFalse(state.lock(UUID()))
        let early = try XCTUnwrap(state.press())
        XCTAssertFalse(state.lock(early))
        XCTAssertTrue(state.hold(early, elapsed: .seconds(1)))
        XCTAssertFalse(state.lock(early))
        XCTAssertEqual(state.authorize(early, microphone: .authorized), .start(audio: true))
        XCTAssertFalse(state.lock(early))
        state.cancel(early)

        let id = try recording(&state)
        XCTAssertFalse(state.lock(early))
        XCTAssertTrue(state.lock(id))
        XCTAssertEqual(state.phase, .locked)
        XCTAssertFalse(state.lock(id))
        XCTAssertEqual(state.release(id), .none, "Lifting the finger that locked")
        XCTAssertEqual(state.release(id), .none)
        XCTAssertEqual(state.phase, .locked)
        XCTAssertEqual(state.press(), id)
        XCTAssertEqual(state.release(id), .finish)
        XCTAssertEqual(state.release(id), .none)
        XCTAssertNil(state.press())
        XCTAssertFalse(state.lock(id))
        XCTAssertTrue(state.finished(id))
    }

    func testInterruptionAndLimitWhileLocked() throws {
        var state = VideoCaptureState()
        let interrupted = try recording(&state)
        XCTAssertTrue(state.lock(interrupted))
        state.cancel(interrupted)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.release(interrupted), .none)
        XCTAssertEqual(state.limit(interrupted), .none)

        let full = try recording(&state)
        XCTAssertTrue(state.lock(full))
        XCTAssertEqual(state.press(), full)
        XCTAssertEqual(state.limit(full), .finish)
        XCTAssertEqual(state.release(full), .none)
        XCTAssertEqual(state.limit(full), .none)
        XCTAssertTrue(state.finished(full))
        XCTAssertFalse(state.finished(full))
    }

    // iOS takes the touch away when the app becomes inactive, either before or after it says so.
    func testLosingTheTouchEndsAHeldRecordingAndLeavesALockedOne() throws {
        var state = VideoCaptureState()
        let tap = try XCTUnwrap(state.press())
        XCTAssertEqual(state.touchLost(tap), .cancel)
        XCTAssertEqual(state.phase, .idle)

        let held = try recording(&state)
        XCTAssertEqual(state.touchLost(held), .finish)
        XCTAssertEqual(state.touchLost(held), .none)
        XCTAssertTrue(state.finished(held))

        let locked = try recording(&state)
        XCTAssertTrue(state.lock(locked))
        XCTAssertEqual(state.touchLost(locked), .none)
        XCTAssertEqual(state.press(), locked)
        XCTAssertEqual(state.touchLost(locked), .none)
        XCTAssertEqual(state.release(locked), .none, "The lost touch cannot end it later")
        XCTAssertEqual(state.phase, .locked)
    }

    func testDragKeepsTheAxisItStartedOn() {
        var zoom = RecordingDrag()
        XCTAssertTrue(zoom.update(CGSize(width: 11, height: -11)) == (0, 0))
        XCTAssertEqual(zoom.axis, .undecided)
        XCTAssertTrue(zoom.update(CGSize(width: 30, height: 100)) == (100, 0))
        XCTAssertEqual(zoom.axis, .zoom)
        XCTAssertTrue(zoom.update(CGSize(width: 300, height: 5)) == (5, 0), "Zooming never locks")
        XCTAssertEqual(zoom.axis, .zoom)

        var lock = RecordingDrag()
        XCTAssertTrue(lock.update(CGSize(width: 36, height: 20)) == (0, 0.5))
        XCTAssertEqual(lock.axis, .lock)
        XCTAssertTrue(lock.update(CGSize(width: 72, height: 20)) == (0, 1))
        XCTAssertTrue(lock.update(CGSize(width: 200, height: 0)) == (0, 1))
        XCTAssertTrue(lock.update(CGSize(width: -40, height: 200)) == (0, 0))
        XCTAssertEqual(lock.axis, .lock)
    }

    func testOnlyAClearLeftwardDragStartsALock() {
        for (travel, axis) in [(CGSize(width: 12, height: 0), RecordingDrag.Axis.lock), (CGSize(width: 0, height: 12), .zoom),
                               (CGSize(width: 40, height: 40), .zoom), (CGSize(width: 40, height: -41), .zoom),
                               (CGSize(width: -90, height: 3), .zoom)] {
            var drag = RecordingDrag()
            _ = drag.update(travel)
            XCTAssertEqual(drag.axis, axis, "\(travel)")
        }
    }

    func testUnsupportedLensOrEncoderCannotSubstituteAnotherQuality() {
        XCTAssertFalse(VideoQuality.uhd30.supports(width: 1920, height: 1080, rates: 24...60, encoder: true))
        XCTAssertFalse(VideoQuality.hd60.supports(width: 1920, height: 1080, rates: 24...30, encoder: true))
        XCTAssertFalse(VideoQuality.uhd30.supports(width: 3840, height: 2160, rates: 24...30, encoder: false))
        XCTAssertTrue(VideoQuality.hd60.supports(width: 1920, height: 1080, rates: 60...60, encoder: true))
        XCTAssertTrue(VideoQuality.uhd30.supports(width: 3840, height: 2160, rates: 24...30, encoder: true))
        XCTAssertTrue(VideoQuality.hd30.supports(width: 1920, height: 1080, rates: 1...30, encoder: true))
        XCTAssertFalse(VideoQuality.hd30.supports(width: 1920, height: 1080, rates: 60...60, encoder: true))
    }

    @MainActor
    func testStoppedCameraDoesNotAuthorizeOrDeliverClips() async {
        let camera = Camera()
        camera.onVideoLimit = { XCTFail("No clip to finish") }
        camera.onVideoInterruption = { _ in XCTFail("No clip to interrupt") }
        camera.onVideoStatus = { _ in XCTFail("No clip to report") }
        camera.stop()
        let available = await camera.supportedVideoQualities()
        XCTAssertTrue(available.isEmpty)
        do {
            try await camera.beginVideo(audio: true)
            XCTFail("Cannot capture without an active lens")
        } catch {}
        camera.cancelVideo()
        do {
            _ = try await camera.endVideo()
            XCTFail("No recording")
        } catch {}
    }

    func testStoppedPhotoSessionMustRestartAndRestoreJPEG() {
        let stopped = PhotoSessionStatus(running: false, interrupted: false, jpegConnected: false)
        XCTAssertEqual(stopped.recover {
            PhotoSessionStatus(running: true, interrupted: false, jpegConnected: true)
        }, .ready)
        XCTAssertEqual(stopped.recover { stopped }, .unavailable)
        XCTAssertEqual(stopped.recover {
            PhotoSessionStatus(running: true, interrupted: false, jpegConnected: false)
        }, .unavailable)
    }

    func testInterruptedOrDisconnectedPhotoSessionCannotStayReady() {
        for session in [PhotoSessionStatus(running: true, interrupted: false, jpegConnected: false),
                        PhotoSessionStatus(running: false, interrupted: true, jpegConnected: true)] {
            XCTAssertEqual(session.recover {
                XCTFail("Only a stopped, uninterrupted session can restart")
                return session
            }, .unavailable)
        }
    }

    func testAStartAsksAnInterruptedPhotoSessionToRunAndIsReadyOnceItDoes() {
        let interrupted = PhotoSessionStatus(running: false, interrupted: true, jpegConnected: true)
        var asked = 0
        XCTAssertEqual(interrupted.recover(starting: true) {
            asked += 1
            return interrupted
        }, .unavailable)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(interrupted.recover(starting: true) {
            PhotoSessionStatus(running: true, interrupted: false, jpegConnected: true)
        }, .ready)
    }

    #if DEBUG
    @MainActor
    private func camera(_ scenario: SyntheticScenario) async throws -> (Camera, Vault, cleanUp: () -> Void) {
        let namespace = UUID()
        let vault = try Vault(namespace: namespace)
        let camera = Camera()
        camera.synthetic = scenario
        camera.useVideoStorage(in: vault)
        await camera.start()
        return (camera, vault, {
            camera.stop()
            DeviceKey(account: namespace.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
        })
    }

    @MainActor
    func testRecordingPassesAMinuteThenCountsDownAndStopsOnce() async throws {
        let (camera, _, cleanUp) = try await camera(.videoLimit)
        defer { cleanUp() }
        var callbacks = 0
        var interruption: VideoCaptureError?
        var countdown: [Int] = []
        camera.onVideoLimit = { callbacks += 1 }
        camera.onVideoInterruption = { interruption = $0 }
        camera.onVideoStatus = { if let seconds = $0.secondsRemaining { countdown.append(seconds) } }
        try await camera.beginVideo(audio: false)
        let deadline = ContinuousClock.now + .seconds(240)
        while callbacks == 0, interruption == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(interruption)
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(countdown.first, 30)
        XCTAssertEqual(countdown, countdown.sorted(by: >))
        let clip = try await camera.endVideo()
        XCTAssertEqual(clip.quality, .hd30)
        XCTAssertEqual(clip.durationMS, 62_000)
        let duration = try await AVURLAsset(url: clip.url).load(.duration)
        XCTAssertEqual(duration.seconds * 1_000, Double(clip.durationMS), accuracy: 1)
        do {
            _ = try await camera.endVideo()
            XCTFail("A late release must not finalize a second draft")
        } catch is CancellationError {}
        XCTAssertEqual(callbacks, 1)
    }

    @MainActor
    func testQualityStoredByBuild6DoesNotChangeTheRecording() async throws {
        let (camera, vault, cleanUp) = try await camera(.capture)
        defer { cleanUp() }
        try await vault.transaction { $0.videoQuality = .hd60 }
        try await camera.beginVideo(audio: true)
        let clip = try await camera.endVideo()
        XCTAssertEqual(clip.quality, .uhd30)
        XCTAssertTrue(clip.hasAudio)
    }

    @MainActor
    func testLensWithout4KRecords1080p() async throws {
        let (camera, _, cleanUp) = try await camera(.videoLens)
        defer { cleanUp() }
        var available = await camera.supportedVideoQualities()
        XCTAssertEqual(available, [.uhd30, .hd30])
        await camera.flip()
        available = await camera.supportedVideoQualities()
        XCTAssertEqual(available, [.hd30])
        try await camera.beginVideo(audio: false)
        let clip = try await camera.endVideo()
        XCTAssertEqual(clip.quality, .hd30)
    }

    @MainActor
    func testScreenStaysAwakeOnlyWhileRecording() async throws {
        let (camera, vault, cleanUp) = try await camera(.capture)
        defer { cleanUp() }
        let app = UIApplication.shared
        XCTAssertFalse(app.isIdleTimerDisabled)
        try await camera.beginVideo(audio: false)
        XCTAssertTrue(app.isIdleTimerDisabled)
        _ = try await camera.endVideo()
        XCTAssertFalse(app.isIdleTimerDisabled)

        try await camera.beginVideo(audio: false)
        camera.cancelVideo()
        XCTAssertFalse(app.isIdleTimerDisabled)

        try await camera.beginVideo(audio: false)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while app.isIdleTimerDisabled, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(app.isIdleTimerDisabled)

        try await camera.beginVideo(audio: false)
        camera.stop()
        XCTAssertFalse(app.isIdleTimerDisabled)

        await camera.start()
        camera.synthetic = .videoMicrophoneFailure
        do {
            try await camera.beginVideo(audio: true)
            XCTFail("The microphone is unavailable")
        } catch VideoCaptureError.microphone {}
        XCTAssertFalse(app.isIdleTimerDisabled)
        let end = ContinuousClock.now + .seconds(5)
        let scratch = try vault.videoFiles.scratch.path
        while try !FileManager.default.contentsOfDirectory(atPath: scratch).isEmpty, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch), [])
    }

    @MainActor
    func testFailedPhotoRecoveryOnlyInvalidatesItsOwnCameraGeneration() async {
        let camera = Camera()
        camera.synthetic = .capture
        await camera.start()
        let old = camera.generation
        camera.stop()
        await camera.start()
        camera.photoUnavailable(for: old)
        XCTAssertEqual(camera.state, .ready)
        camera.photoUnavailable(for: camera.generation)
        XCTAssertEqual(camera.state, .unavailable)
    }
    #endif

    private func frame(_ index: Int, width: Int = 1920, height: Int = 1080, fps: Int32 = 60) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           options, &pixel), kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                    formatDescriptionOut: &format), noErr)
        let start = CMTime(value: 150, timescale: 1)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps),
                                        presentationTimeStamp: start + CMTime(value: Int64(index), timescale: fps),
                                        decodeTimeStamp: .invalid)
        return try CMSampleBuffer(imageBuffer: image, formatDescription: XCTUnwrap(format), sampleTiming: timing)
    }

    private func audio(_ index: Int, count: Int = 800) throws -> CMSampleBuffer {
        try audio(at: CMTime(value: Int64(index + 9000), timescale: 60), count: count)
    }

    private func audio(at start: CMTime, count: Int, rate: Double = 48_000) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                                                 channels: 1, interleaved: true))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        pcm.frameLength = AVAudioFrameCount(count)
        memset(try XCTUnwrap(pcm.int16ChannelData)[0], 0, count * 2)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
                                        presentationTimeStamp: start,
                                        decodeTimeStamp: .invalid)
        var size = 2
        XCTAssertEqual(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                            makeDataReadyCallback: nil, refcon: nil,
                                            formatDescription: format.formatDescription, sampleCount: count,
                                            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                            sampleBufferOut: &sample), noErr)
        let buffer = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
                                                                     blockBufferMemoryAllocator: nil, flags: 0,
                                                                     bufferList: pcm.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(buffer), noErr)
        return buffer
    }

    func testMutedExportPreservesPortraitAndRemovesAudio() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: true)
        for i in 0..<12 {
            try writer.appendVideo(frame(i))
            try writer.appendAudio(audio(i))
            try await Task.sleep(for: .milliseconds(17))
        }
        let original = try await writer.finish()
        XCTAssertTrue(original.hasAudio)
        XCTAssertEqual(original.quality, .hd60)
        XCTAssertEqual(original.durationMS, 200)
        let muted = try await original.mutedCopy()
        XCTAssertFalse(muted.hasAudio)
        XCTAssertNotEqual(original.url, muted.url)
        XCTAssertEqual(muted.durationMS, 200)
        for clip in [original, muted] {
            let asset = AVURLAsset(url: clip.url)
            let tracks = try await asset.load(.tracks)
            XCTAssertEqual(tracks.filter { $0.mediaType == .audio }.count, clip === original ? 1 : 0)
            let video = try XCTUnwrap(tracks.first { $0.mediaType == .video })
            let (rate, transform, size, time) = try await video.load(.nominalFrameRate, .preferredTransform,
                                                                    .naturalSize, .timeRange)
            XCTAssertEqual(time.start, .zero)
            XCTAssertEqual(rate, 60, accuracy: 0.1)
            XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
            XCTAssertEqual(CGRect(origin: .zero, size: size).applying(transform).size, CGSize(width: 1080, height: 1920))
            XCTAssertLessThan(transform.a * transform.d - transform.b * transform.c, 0)
            let metadata = try await asset.load(.commonMetadata)
            XCTAssertTrue(metadata.isEmpty)
            clip.discard()
            XCTAssertFalse(FileManager.default.fileExists(atPath: clip.url.path))
        }
    }

    private func soundTrack(_ draft: VideoDraft) async throws -> CMTimeRange {
        let tracks = try await AVURLAsset(url: draft.url).loadTracks(withMediaType: .audio)
        return try await XCTUnwrap(tracks.first).load(.timeRange)
    }

    func testMissingInteriorMicrophoneBuffersBecomeSilence() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: false)
        for i in 0..<8 {
            try writer.appendVideo(frame(i))
            if i < 3 { try writer.appendAudio(audio(i)) }
            try await Task.sleep(for: .milliseconds(17))
        }
        XCTAssertFalse(writer.audioComplete)
        // Four missing PCM buffers amount to 67 ms.
        try writer.appendAudio(audio(7))
        XCTAssertTrue(writer.audioComplete)
        XCTAssertFalse(writer.soundLost)
        let draft = try await writer.finish()
        XCTAssertEqual(draft.durationMS, 133)
        let sound = try await soundTrack(draft)
        XCTAssertEqual(sound.end.seconds, 8.0 / 60, accuracy: 0.022)
    }

    func testMissingMicrophoneTailBecomesSilence() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: false)
        for i in 0..<12 {
            try writer.appendVideo(frame(i))
            if i < 8 { try writer.appendAudio(audio(i)) }
            try await Task.sleep(for: .milliseconds(17))
        }
        XCTAssertFalse(writer.audioComplete)
        let draft = try await writer.finish()
        XCTAssertEqual(draft.durationMS, 200)
        let sound = try await soundTrack(draft)
        XCTAssertEqual(sound.end.seconds, 0.2, accuracy: 0.022)
    }

    // A buffer can repeat sound, arrive in a format the file cannot take, or find the writer busy.
    func testUnusableMicrophoneBuffersDoNotEndRecording() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd30, audio: true, angle: 90, front: false)
        func start(_ i: Int) -> CMTime { CMTime(value: Int64(4_500 + i), timescale: 30) }
        for i in 0..<15 {
            try writer.appendVideo(CMSampleBuffer(copying: frame(0, fps: 30), withNewTiming: [
                CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: start(i),
                                   decodeTimeStamp: .invalid)]))
            switch i {
            case 5: // Starts 10 ms early.
                try writer.appendAudio(audio(at: start(i) - CMTime(value: 480, timescale: 48_000), count: 2_080))
            case 6: // Already have all of it.
                try writer.appendAudio(audio(at: start(i - 1), count: 1_600))
                try writer.appendAudio(audio(at: start(i), count: 1_600))
            case 8: try writer.appendAudio(audio(at: start(i), count: 1_470, rate: 44_100))
            case 9: try writer.appendAudio(audio(at: .invalid, count: 1_600))
            default: try writer.appendAudio(audio(at: start(i), count: 1_600))
            }
            try await Task.sleep(for: .milliseconds(34))
        }
        XCTAssertTrue(writer.audioComplete)
        let draft = try await writer.finish()
        XCTAssertEqual(draft.durationMS, 500)
        let sound = try await soundTrack(draft)
        XCTAssertEqual(sound.end.seconds, 0.5, accuracy: 0.022)
    }

    /// Waits for the encoder, so a slow machine does not lose this frame.
    private func appendFrame(_ index: Int, to writer: VideoRecorder) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !writer.videoReady || !writer.audioReady, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(writer.videoReady && writer.audioReady)
        try writer.appendVideo(frame(index, fps: 30))
    }

    func testBusySoundInputLosesABufferAndNotTheClip() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd30, audio: true, angle: 90, front: false)
        for i in 0..<10 {
            try await appendFrame(i, to: writer)
            // The first refused buffer is sound. The second needs silence before it.
            writer.simulatesBusyAudio = i == 4 || i == 5 || i == 9
            let end = writer.audioEnd
            try writer.appendAudio(audio(i * 2, count: 1_600))
            if writer.simulatesBusyAudio {
                XCTAssertNotNil(end)
                XCTAssertEqual(writer.audioEnd, end, "Buffer \(i) was not refused")
                XCTAssertFalse(writer.audioComplete)
            } else {
                XCTAssertEqual(writer.audioEnd, CMTime(value: Int64(4_501 + i), timescale: 30))
            }
            writer.simulatesBusyAudio = false
        }
        XCTAssertFalse(writer.soundLost)
        let draft = try await writer.finish()
        XCTAssertEqual(draft.durationMS, 333)
        let sound = try await soundTrack(draft)
        XCTAssertEqual(sound.end.seconds, 1.0 / 3, accuracy: 0.022)
    }

    /// Records 200 ms. The microphone starts `offset` seconds after the picture, and its last buffer ends at `soundEnd`.
    private func shortClip(rate: Double, offset: Double, soundEnd: Double, release: Double?) async throws -> VideoDraft {
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: 150 + seconds, preferredTimescale: 1_000_000_000) }
        let writer = try VideoRecorder(files: files, quality: .hd30, audio: true, angle: 90, front: false)
        let early = Int(0.1 * rate), late = Int(((soundEnd - offset) * rate).rounded()) - early
        for i in 0..<6 {
            try await appendFrame(i, to: writer)
            if i == 3 { try writer.appendAudio(audio(at: time(offset), count: early, rate: rate)) }
        }
        if let release { XCTAssertTrue(writer.waitForAudio(until: time(release))) }
        try writer.appendAudio(audio(at: time(offset + Double(early) / rate), count: late, rate: rate))
        if release != nil { XCTAssertTrue(writer.audioComplete, "Still waiting for sound that will not come") }
        return try await writer.finish()
    }

    // Sound is cut to whole samples, first the microphone's and then the file's.
    func testReleaseOneAACPacketBeforeTheEndKeepsClip() async throws {
        try files.prepare()
        for rate in [48_000.0, 44_100, 16_000, 8_000] {
            for offset in [0, 0.000_015, 0.000_035] {
                for late in [-0.000_005, 0.000_002, 0.000_015, 0.000_05, 0.000_1] {
                    let release = 0.2 - VideoAudioTiming.packet.seconds + late
                    do {
                        let draft = try await shortClip(rate: rate, offset: offset, soundEnd: 0.25, release: release)
                        XCTAssertTrue((178...200).contains(draft.durationMS), "\(draft.durationMS)")
                        let sound = try await soundTrack(draft)
                        XCTAssertEqual(sound.end.seconds, release, accuracy: 1 / rate + 2 / 48_000)
                        draft.discard()
                    } catch { XCTFail("Lost at \(rate) Hz, \(offset) s, \(late) s") }
                }
            }
        }
    }

    func testSoundThatStopsOneAACPacketBeforeTheEndKeepsClip() async throws {
        try files.prepare()
        for rate in [48_000.0, 44_100, 16_000, 8_000] {
            for microseconds in [2.0, 8, 14, 20] {
                let end = 0.2 - VideoAudioTiming.packet.seconds + 0.000_001
                let samples = ((end - microseconds / 1_000_000) * rate).rounded(.down)
                let offset = end - samples / rate
                do {
                    let draft = try await shortClip(rate: rate, offset: offset, soundEnd: end, release: nil)
                    XCTAssertEqual(draft.durationMS, 200)
                    draft.discard()
                } catch { XCTFail("Lost at \(rate) Hz, \(offset) s") }
            }
        }
    }

    func testMicrophoneStartupDelayAndOnePartialAACPacketAreAllowed() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: false)
        for i in 0..<12 {
            try writer.appendVideo(frame(i))
            if (3..<11).contains(i) { try writer.appendAudio(audio(i)) }
            try await Task.sleep(for: .milliseconds(17))
        }
        let draft = try await writer.finish()
        XCTAssertTrue(draft.hasAudio)
        XCTAssertEqual(draft.durationMS, 200)
    }

    func testShort4KCapture() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .uhd30, audio: false, angle: 90, front: false)
        for i in 0..<3 {
            try writer.appendVideo(frame(i, width: 3840, height: 2160, fps: 30))
            try await Task.sleep(for: .milliseconds(34))
        }
        let clip = try await writer.finish()
        XCTAssertEqual(clip.quality, .uhd30)
        XCTAssertEqual(clip.durationMS, 100)
        XCTAssertFalse(clip.hasAudio)
        let tracks = try await AVURLAsset(url: clip.url).load(.tracks)
        let transform = try await XCTUnwrap(tracks.first).load(.preferredTransform)
        XCTAssertGreaterThan(transform.a * transform.d - transform.b * transform.c, 0)
        clip.discard()
    }

    func test4KReleaseBetweenFinalVideoFrameAndMicrophoneCallback() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .uhd30, audio: true, angle: 90, front: false)
        for i in 0..<6 {
            try writer.appendVideo(frame(i, width: 3840, height: 2160, fps: 30))
            if i < 5 {
                try writer.appendAudio(audio(i * 2))
                try writer.appendAudio(audio(i * 2 + 1))
            }
            try await Task.sleep(for: .milliseconds(34))
        }
        // Release at 190 ms. Audio has reached the last frame's start
        // (167 ms). The next callback crosses the release boundary.
        let release = VideoRelease()
        let id = UUID()
        release.mark(id, at: CMTime(value: 150_190, timescale: 1_000))
        // The finishing task can start later than the physical release.
        release.mark(id, at: CMTime(value: 150_220, timescale: 1_000))
        XCTAssertNil(release.time(for: UUID()))
        XCTAssertTrue(writer.waitForAudio(until: try XCTUnwrap(release.time(for: id))))
        try writer.appendVideo(frame(6, width: 3840, height: 2160, fps: 30))
        try writer.appendAudio(audio(10, count: 1_600))
        XCTAssertTrue(writer.audioComplete)
        let draft = try await writer.finish()
        XCTAssertEqual(draft.quality, .uhd30)
        XCTAssertEqual(draft.durationMS, 200)
        XCTAssertTrue(draft.hasAudio)
        let tracks = try await AVURLAsset(url: draft.url).loadTracks(withMediaType: .audio)
        let timing = try await XCTUnwrap(tracks.first).load(.timeRange)
        XCTAssertEqual(timing.end.seconds, 0.190, accuracy: 0.002)
    }

    func test4KReleaseAtStartOfLastFramePreservesRateWithoutPostReleaseSound() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .uhd30, audio: true, angle: 90, front: false)
        for i in 0..<6 {
            try writer.appendVideo(frame(i, width: 3840, height: 2160, fps: 30))
            if i < 5 { try writer.appendAudio(audio(i * 2, count: 1_600)) }
            try await Task.sleep(for: .milliseconds(34))
        }
        if writer.waitForAudio(until: CMTime(value: 150_170, timescale: 1_000)) {
            try writer.appendAudio(audio(10, count: 1_600))
        }
        let draft = try await writer.finish()
        XCTAssertEqual(draft.quality, .uhd30)
        XCTAssertEqual(draft.durationMS, 170, accuracy: 1)
        let asset = AVURLAsset(url: draft.url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let timing = try await XCTUnwrap(tracks.first).load(.timeRange)
        XCTAssertLessThanOrEqual(timing.end.seconds, 0.171)
    }

    func testCancellationAndFailureRemovePartialFiles() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: false, angle: 90, front: false)
        try writer.appendVideo(frame(0))
        writer.cancel()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [])
        let empty = try VideoRecorder(files: files, quality: .hd60, audio: false, angle: 90, front: false)
        do {
            _ = try await empty.finish()
            XCTFail("No frames were delivered")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [])
        let invalid = try VideoRecorder(files: files, quality: .hd60, audio: false, angle: 90, front: false)
        XCTAssertThrowsError(try invalid.appendVideo(frame(0, width: 1280, height: 720)))
        invalid.cancel()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [])
    }

    func testMissingAudioAndDiscontinuousFramesRejectPartialRecording() async throws {
        try files.prepare()
        let silent = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: false)
        try silent.appendVideo(frame(0))
        do {
            _ = try await silent.finish()
            XCTFail("Requested audio never arrived")
        } catch {}
        let dropped = try VideoRecorder(files: files, quality: .hd60, audio: false, angle: 90, front: false)
        try dropped.appendVideo(frame(0))
        try await Task.sleep(for: .milliseconds(17))
        try dropped.appendVideo(frame(1))
        XCTAssertThrowsError(try dropped.appendVideo(frame(30)))
        do {
            _ = try await dropped.finish()
            XCTFail("The valid prefix of a failed recording must never become a draft")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [])
    }

    func testTrackFormatAndTruncatedOutputAreRejected() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: false, angle: 0, front: false)
        for i in 0..<6 {
            try writer.appendVideo(frame(i))
            try await Task.sleep(for: .milliseconds(17))
        }
        let clip = try await writer.finish()
        let duration = CMTime(value: 1, timescale: 10)
        do {
            _ = try await VideoDraft.validated(files: files, url: clip.url, quality: .uhd30, audio: false,
                                               duration: duration, transform: .identity)
            XCTFail("1080p must never be labeled as 4K")
        } catch {}
        let file = try FileHandle(forWritingTo: clip.url)
        try file.truncate(atOffset: 32)
        try file.close()
        do {
            _ = try await VideoDraft.validated(files: files, url: clip.url, quality: .hd60, audio: false,
                                               duration: duration, transform: .identity)
            XCTFail("The container has no playable tracks")
        } catch {}
    }

    func testBoundsFollowTheFormatAndStartingNeedsSpace() throws {
        func check(_ bytes: Int, _ milliseconds: Int64, _ quality: VideoQuality) throws {
            try VideoDraft.checkBounds(bytes: bytes, duration: CMTime(value: milliseconds, timescale: 1_000), quality: quality)
        }
        XCTAssertEqual(VideoLimit.bytes, 500_000_000)
        XCTAssertLessThan(VideoLimit.bytes, VideoParts.maximumClearSize)
        XCTAssertNoThrow(try check(500_000_000, 480_000, .hd30))
        XCTAssertThrowsError(try check(500_000_001, 480_000, .hd30)) {
            XCTAssertEqual($0 as? VideoCaptureError, .tooLarge)
        }
        XCTAssertThrowsError(try check(1_024, 0, .hd30))
        XCTAssertThrowsError(try check(0, 1_000, .hd30))
        for older in [VideoQuality.uhd30, .hd60] {
            XCTAssertNoThrow(try check(1_024, 60_000, older))
            XCTAssertThrowsError(try check(1_024, 60_001, older))
        }
        try files.prepare()
        let low = VideoFiles(root: root) { _ in 500 }
        XCTAssertThrowsError(try VideoRecorder(files: low, quality: .uhd30, audio: false, angle: 90, front: false)) {
            XCTAssertEqual($0 as? VideoCaptureError, .insufficientSpace)
        }
    }

    // A slot can run almost one frame ahead of a fast camera.
    func testReleaseJustAfterAFrameThatRanAheadStillFinishes() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd30, audio: true, angle: 90, front: false)
        let interval = CMTime(value: 965, timescale: 30_000)
        var last = CMTime.zero
        for i in 0..<21 {
            last = CMTime(value: 150, timescale: 1) + CMTimeMultiply(interval, multiplier: Int32(i))
            try writer.appendVideo(CMSampleBuffer(copying: frame(0, fps: 30), withNewTiming: [
                CMSampleTimingInfo(duration: interval, presentationTimeStamp: last, decodeTimeStamp: .invalid)]))
            if i < 20 { try writer.appendAudio(audio(at: last, count: 1_544)) }
            try await Task.sleep(for: .milliseconds(34))
        }
        if writer.waitForAudio(until: last + CMTime(value: 1, timescale: 1_000)) {
            try writer.appendAudio(audio(at: last, count: 1_544))
        }
        XCTAssertTrue(writer.audioComplete)
        let draft = try await writer.finish()
        XCTAssertEqual(Double(draft.durationMS), (last.seconds - 150) * 1_000, accuracy: 25)
    }
}
