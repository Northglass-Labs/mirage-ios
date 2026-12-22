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

    func testCutoffRequiresExactFrameCountAndRecentSamplesAtDeadline() {
        XCTAssertEqual(VideoCaptureLimit.seconds, 60)
        let now = ContinuousClock.now
        for (quality, frames) in [(VideoQuality.hd60, 3_600), (.uhd30, 1_800)] {
            var limit = VideoCaptureLimit(quality: quality)
            XCTAssertEqual(limit.deadlineError(at: now), .interrupted)
            for index in 0..<frames {
                XCTAssertFalse(limit.atLimit)
                if index == frames - quality.fps / 2 - 1 {
                    XCTAssertEqual(limit.deadlineError(at: now), .interrupted)
                }
                if index == frames - quality.fps / 2 { XCTAssertNil(limit.deadlineError(at: now)) }
                limit.recordFrame(at: now)
            }
            XCTAssertTrue(limit.atLimit)
            XCTAssertEqual(limit.duration, CMTime(value: 60, timescale: 1))
            XCTAssertNil(limit.deadlineError(at: now))
            XCTAssertEqual(limit.deadlineError(at: now + .milliseconds(250)), .interrupted)
        }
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

    func testUnsupportedLensOrEncoderCannotSubstituteAnotherQuality() {
        XCTAssertFalse(VideoQuality.uhd30.supports(width: 1920, height: 1080, rates: 24...60, encoder: true))
        XCTAssertFalse(VideoQuality.hd60.supports(width: 1920, height: 1080, rates: 24...30, encoder: true))
        XCTAssertFalse(VideoQuality.uhd30.supports(width: 3840, height: 2160, rates: 24...30, encoder: false))
        XCTAssertTrue(VideoQuality.hd60.supports(width: 1920, height: 1080, rates: 60...60, encoder: true))
        XCTAssertTrue(VideoQuality.uhd30.supports(width: 3840, height: 2160, rates: 24...30, encoder: true))
    }

    @MainActor
    func testStoppedCameraDoesNotAuthorizeOrDeliverClips() async {
        let camera = Camera()
        camera.onVideoLimit = { XCTFail("No clip to finish") }
        camera.onVideoInterruption = { _ in XCTFail("No clip to interrupt") }
        camera.stop()
        let available = await camera.supportedVideoQualities()
        XCTAssertTrue(available.isEmpty)
        do {
            try await camera.beginVideo(quality: .hd60, audio: true)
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

    #if DEBUG
    @MainActor
    func testMinuteOfGeneratedFramesStopsOnceAndFinalizesExactlySixtySeconds() async throws {
        let namespace = UUID()
        defer {
            DeviceKey(account: namespace.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
        }
        let camera = Camera()
        camera.synthetic = .videoLimit
        camera.useVideoStorage(in: try Vault(namespace: namespace))
        await camera.start()
        defer { camera.stop() }
        var callbacks = 0
        var interruption: VideoCaptureError?
        camera.onVideoLimit = { callbacks += 1 }
        camera.onVideoInterruption = { interruption = $0 }
        try await camera.beginVideo(quality: .hd60, audio: false)
        let deadline = ContinuousClock.now + .seconds(240)
        while callbacks == 0, interruption == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(interruption)
        XCTAssertEqual(callbacks, 1)
        let clip = try await camera.endVideo()
        XCTAssertEqual(clip.durationMS, 60_000)
        let duration = try await AVURLAsset(url: clip.url).load(.duration)
        XCTAssertEqual(duration, CMTime(value: 60, timescale: 1))
        do {
            _ = try await camera.endVideo()
            XCTFail("A late release must not finalize a second draft")
        } catch is CancellationError {}
        XCTAssertEqual(callbacks, 1)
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
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                 channels: 1, interleaved: true))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        pcm.frameLength = AVAudioFrameCount(count)
        memset(try XCTUnwrap(pcm.int16ChannelData)[0], 0, count * 2)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(value: Int64(index + 9000), timescale: 60),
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

    func testMissingInteriorMicrophoneBuffersInvalidateRecording() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: false)
        for i in 0..<8 {
            try writer.appendVideo(frame(i))
            if i < 3 { try writer.appendAudio(audio(i)) }
            try await Task.sleep(for: .milliseconds(17))
        }
        // Four missing PCM buffers amount to 67 ms, inside the startup allowance.
        XCTAssertThrowsError(try writer.appendAudio(audio(7))) {
            XCTAssertEqual($0 as? VideoCaptureError, .invalid)
        }
        do {
            _ = try await writer.finish()
            XCTFail("A discontinuous microphone stream must not produce a draft")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [])
    }

    func testMissingMicrophoneTailCannotBePaddedIntoADraft() async throws {
        try files.prepare()
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: true, angle: 90, front: false)
        for i in 0..<12 {
            try writer.appendVideo(frame(i))
            if i < 8 { try writer.appendAudio(audio(i)) }
            try await Task.sleep(for: .milliseconds(17))
        }
        do {
            _ = try await writer.finish()
            XCTFail("The submitted microphone stream ended 67 ms before the video")
        } catch {
            XCTAssertEqual(error as? VideoCaptureError, .invalid)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.scratch.path), [])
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

    func testBoundsIncludeEncryptionAndPreflightChecksSpace() throws {
        XCTAssertThrowsError(try VideoDraft.checkBounds(bytes: 268_433_665, duration: CMTime(value: 60, timescale: 1)))
        XCTAssertThrowsError(try VideoDraft.checkBounds(bytes: 1024, duration: CMTime(value: 60_001, timescale: 1000)))
        XCTAssertThrowsError(try VideoDraft.checkBounds(bytes: 0, duration: .zero))
        XCTAssertNoThrow(try VideoDraft.checkBounds(bytes: 268_433_664, duration: CMTime(value: 60, timescale: 1)))
        try files.prepare()
        let low = VideoFiles(root: root) { _ in 500 }
        XCTAssertThrowsError(try VideoRecorder(files: low, quality: .uhd30, audio: false, angle: 90, front: false)) {
            XCTAssertEqual($0 as? VideoCaptureError, .insufficientSpace)
        }
    }
}
