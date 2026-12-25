@preconcurrency import AVFoundation
import Synchronization
import XCTest
@testable import Mirage

final class AutomaticRecorderTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var files: VideoFiles { VideoFiles(root: root) { _ in 1 << 30 } }

    override func setUp() async throws { try files.prepare() }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var scratch: [String] {
        get throws { try FileManager.default.contentsOfDirectory(atPath: files.scratch.path) }
    }

    // MARK: Frame clock

    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: 150 + seconds, preferredTimescale: 1_000_000_000) }

    func testSlowCameraClockStaysInSyncForTenMinutes() {
        var clock = FrameClock(fps: 30)
        var writtenFrames = 0
        for index in 0..<Int(600 * 29.99) {
            switch clock.accept(time(Double(index) / 29.99)) {
            case .write(let repeats): writtenFrames += repeats + 1
            case .skip: break
            case .gap: XCTFail("A slow clock is not a gap")
            }
        }
        XCTAssertEqual(writtenFrames, 18_000, accuracy: 1)
        XCTAssertEqual(clock.frames, writtenFrames)
    }

    // The front camera drifted 114.7 ms from 1/30-second slots in eight minutes.
    func testMeasuredDriftNeverMovesAFrameByMoreThanOneSlotInEitherDirection() {
        for direction in [1.0, -1.0] {
            var clock = FrameClock(fps: 30)
            let interval = (1 + direction * 0.1147 / 480) / 30
            var written = 0, adjustments = 0, last = 0.0
            for index in 0..<Int(480 / interval) {
                last = Double(index) * interval
                switch clock.accept(time(last)) {
                case .write(let repeats):
                    let slot = Double(written + repeats) / 30
                    XCTAssertLessThanOrEqual(abs(slot - last), 1.0 / 30)
                    written += repeats + 1
                    adjustments += repeats
                case .skip: adjustments += 1
                case .gap: XCTFail("Drift is not a gap")
                }
            }
            XCTAssertEqual(Double(written) / 30, last + 1.0 / 30, accuracy: 1.0 / 30)
            XCTAssertTrue((3...4).contains(adjustments), "\(adjustments) adjustments for 3.4 frames of drift")
        }
    }

    // Without some slack, a frame that lands between two slots would repeat
    // and skip in turn for as long as the drift stays inside the jitter.
    func testJitterBetweenSlotsDoesNotStutter() {
        var clock = FrameClock(fps: 30)
        XCTAssertEqual(clock.accept(time(0)), .write(repeats: 0))
        for index in 1..<300 {
            let jitter = index.isMultiple(of: 2) ? 0.002 : -0.002
            XCTAssertEqual(clock.accept(time((Double(index) + 0.5) / 30 + jitter)), .write(repeats: 0))
        }
    }

    func testDroppedFrameRepeatsThePreviousImage() {
        var clock = FrameClock(fps: 30)
        XCTAssertEqual([0, 1, 3].map { clock.accept(time($0 / 30)) },
                       [.write(repeats: 0), .write(repeats: 0), .write(repeats: 1)])
        XCTAssertEqual(clock.frames, 4)
    }

    func testEarlyDuplicateIsSkipped() {
        var clock = FrameClock(fps: 30)
        XCTAssertEqual([0, 1, 1].map { clock.accept(time($0 / 30)) },
                       [.write(repeats: 0), .write(repeats: 0), .skip])
        XCTAssertEqual(clock.frames, 2)
    }

    func testLongStallIsAGap() {
        var clock = FrameClock(fps: 30)
        XCTAssertEqual(clock.accept(time(0)), .write(repeats: 0))
        XCTAssertNotEqual(clock.accept(time(0.25)), .gap)
        XCTAssertEqual(clock.accept(time(0.501)), .gap)
        XCTAssertEqual(clock.accept(time(-1)), .gap, "A clock that jumps back cannot be followed")
        XCTAssertEqual(clock.accept(.invalid), .gap)
    }

    func testABusyEncoderIsNoGapHoweverLongItLasts() {
        var clock = FrameClock(fps: 30)
        for index in 0..<30 { XCTAssertEqual(clock.accept(time(Double(index) / 30)), .write(repeats: 0)) }
        for index in 30..<42 { XCTAssertTrue(clock.skip(time(Double(index) / 30))) }
        XCTAssertEqual(clock.frames, 30, "Nothing was written")
        XCTAssertEqual(clock.accept(time(1.4)), .write(repeats: 12))
        XCTAssertEqual(clock.frames, 43)
        XCTAssertEqual(clock.accept(time(43.0 / 30)), .write(repeats: 0))
    }

    func testACameraThatStopsIsAGapAlsoWhileTheEncoderIsBusy() {
        var clock = FrameClock(fps: 30)
        XCTAssertFalse(clock.skip(time(-5)))
        XCTAssertEqual(clock.accept(time(0)), .write(repeats: 0), "Nothing had begun")
        XCTAssertTrue(clock.skip(time(0.1)))
        XCTAssertEqual(clock.accept(time(0.361)), .gap)
        // Frames that come after the stop don't hide it.
        for start in [0.361, 0.394, 0.427] { XCTAssertFalse(clock.skip(time(start))) }
        XCTAssertFalse(clock.skip(.invalid))
        XCTAssertEqual(clock.accept(time(0.46)), .gap)
    }

    // MARK: Generated camera

    private enum Picture { case black, noise }

    /// Everything a camera and microphone would deliver, as fast as the encoders accept it.
    private struct Take {
        var seconds: Double
        var picture = Picture.noise
        var audio = true
        var cameraRate = 30.0
        /// A white frame and a tone start here.
        var marker: Double?
        /// Sound that never reaches the app.
        var missing: Range<Double>?
        /// Return true to lose this frame.
        var drops: (Int) throws -> Bool = { _ in false }
        var recorded: (Double) -> Void = { _ in }
    }

    private static func image(_ quality: VideoQuality, luma: UInt8?) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, quality.width, quality.height,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, options, &pixel), kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0..<2 {
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, plane))
            let count = CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane)
            memset(bytes, plane == 0 ? Int32(luma ?? 16) : 128, count)
            // Enough detail to reach the target rate. A whole frame of it encodes very slowly here.
            if plane == 0, luma == nil { arc4random_buf(bytes, count / 32) }
        }
        return image
    }

    private static func sound(at start: Double, count: Int, tone: Double?) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                 channels: 1, interleaved: true))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        pcm.frameLength = AVAudioFrameCount(count)
        let samples = try XCTUnwrap(pcm.int16ChannelData)[0]
        for index in 0..<count {
            let now = start + Double(index) / 48_000
            samples[index] = tone.map { now >= $0 } == true ? Int16(16_000 * sin(now * 1_000 * 2 * .pi)) : 0
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(value: Int64(((150 + start) * 48_000).rounded()),
                                                                      timescale: 48_000),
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

    private func frame(_ image: CVPixelBuffer, at start: Double) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                    formatDescriptionOut: &format), noErr)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time(start),
                                        decodeTimeStamp: .invalid)
        return try CMSampleBuffer(imageBuffer: image, formatDescription: XCTUnwrap(format), sampleTiming: timing)
    }

    /// Returns how many times the recorder asked to stop.
    @discardableResult
    private func feed(_ recorder: AutomaticRecorder, _ take: Take, source: VideoQuality = .uhd30) async throws -> Int {
        let images = try take.picture == .black ? [Self.image(source, luma: 16)]
            : (0..<6).map { _ in try Self.image(source, luma: nil) }
        let white = try Self.image(source, luma: 235)
        var stops = 0, extra = 0, heard = 0
        for index in 0..<Int((take.seconds * take.cameraRate).rounded()) {
            let start = Double(index) / take.cameraRate
            let deadline = ContinuousClock.now + .seconds(10)
            while !recorder.videoReady || !recorder.audioReady {
                guard ContinuousClock.now < deadline else { throw VideoCaptureError.interrupted }
                try await Task.sleep(for: .milliseconds(1))
            }
            if try !take.drops(index) {
                let flash = take.marker.map { start >= $0 } == true
                if try recorder.appendVideo(frame(flash ? white : images[index % images.count], at: start)) { stops += 1 }
            }
            if take.audio {
                // The microphone has its own steady clock.
                let end = Int(((start + 1 / take.cameraRate) * 48_000).rounded())
                let lost = take.missing.map { Int($0.lowerBound * 48_000)..<Int($0.upperBound * 48_000) } ?? end..<end
                for part in [heard..<min(end, max(heard, lost.lowerBound)), max(heard, min(end, lost.upperBound))..<end]
                where !part.isEmpty {
                    if try recorder.appendAudio(Self.sound(at: Double(part.lowerBound) / 48_000, count: part.count,
                                                           tone: take.marker)) { stops += 1 }
                }
                heard = end
            }
            take.recorded(start)
            if stops > 0 { extra += 1 }
            if extra == 20 { break } // The camera keeps running for a moment.
        }
        return stops
    }

    private func makeRecorder(_ plan: RecordingPlan = .automatic, audio: Bool = true, files: VideoFiles? = nil,
                          limits: RecordingLimits = .init(), status: @escaping (RecordingStatus) -> Void = { _ in },
                          released: @escaping () -> CMTime? = { nil }) throws -> AutomaticRecorder {
        try AutomaticRecorder(files: files ?? self.files, plan: plan, audio: audio, angle: 90, front: false,
                              limits: limits, released: released, status: status)
    }

    private func size(_ draft: VideoDraft) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: draft.url.path)[.size] as? Int)
    }

    /// Decode the whole file. Return when the white frame shows and the tone starts.
    private func markers(in draft: VideoDraft) async throws -> (flash: Double, tone: Double, frames: Int) {
        let asset = AVURLAsset(url: draft.url)
        let reader = try AVAssetReader(asset: asset)
        let picture = try await asset.loadTracks(withMediaType: .video)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        let video = AVAssetReaderTrackOutput(
            track: try XCTUnwrap(picture.first),
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        let audio = AVAssetReaderTrackOutput(
            track: try XCTUnwrap(sound.first),
            outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                             AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                             AVLinearPCMIsNonInterleaved: false])
        reader.add(video)
        reader.add(audio)
        XCTAssertTrue(reader.startReading())
        var flash = Double.nan, tone = Double.nan, frames = 0
        while let sample = video.copyNextSampleBuffer() {
            guard let image = sample.imageBuffer else { continue }
            frames += 1
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRowOfPlane(image, 0) * (CVPixelBufferGetHeightOfPlane(image, 0) / 2)
            let light = (0..<256).reduce(0) { $0 + Int(bytes[row + $1 * 4]) } / 256
            if flash.isNaN, light > 200 { flash = sample.presentationTimeStamp.seconds }
        }
        while let sample = audio.copyNextSampleBuffer() {
            guard tone.isNaN, let block = sample.dataBuffer else { continue }
            let data = try block.dataBytes()
            let loud = data.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).firstIndex { abs(Int($0)) > 4_000 } }
            if let loud { tone = sample.presentationTimeStamp.seconds + Double(loud) / 48_000 }
        }
        XCTAssertEqual(reader.status, .completed)
        return (flash, tone, frames)
    }

    // MARK: Choosing a file

    func testLimitsLeaveRoomForUnwrittenData() {
        let limits = RecordingLimits()
        XCTAssertEqual(limits.ultraBytes, 100_000_000)
        XCTAssertEqual(limits.ultraCutoff, 98_000_000)
        XCTAssertEqual(limits.bytes, 500_000_000)
        XCTAssertEqual(limits.cutoff, 496_000_000)
        XCTAssertEqual(limits.seconds, 7_200)
    }

    func testShortClipKeeps4K() async throws {
        let recorder = try makeRecorder()
        let stops = try await feed(recorder, Take(seconds: 2))
        let draft = try await recorder.finish()
        XCTAssertEqual(stops, 0)
        XCTAssertEqual(draft.quality, .uhd30)
        XCTAssertEqual(draft.durationMS, 2_000)
        XCTAssertTrue(draft.hasAudio)
        XCTAssertEqual(try scratch, [draft.url.lastPathComponent])
    }

    func testClipOverByteLimitKeeps1080p() async throws {
        let recorder = try makeRecorder(limits: RecordingLimits(ultraBytes: 1_000_000))
        try await feed(recorder, Take(seconds: 3))
        XCTAssertEqual(try scratch.count, 1, "The 4K file goes as soon as it is too large")
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertEqual(draft.durationMS, 3_000)
        XCTAssertEqual(try scratch, [draft.url.lastPathComponent])
        let tracks = try await AVURLAsset(url: draft.url).loadTracks(withMediaType: .video)
        let (size, rate) = try await XCTUnwrap(tracks.first).load(.naturalSize, .nominalFrameRate)
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(rate, 30, accuracy: 0.1)
    }

    // The running size can pass the cutoff check and still finish too large.
    func testFinished4KFileMustFitTheExactLimit() async throws {
        let recorder = try makeRecorder(limits: RecordingLimits(ultraBytes: 40_000))
        try await feed(recorder, Take(seconds: 0.4))
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertEqual(try scratch, [draft.url.lastPathComponent])
    }

    func testClipAtSixtySecondsStays4K() async throws {
        let recorder = try makeRecorder(audio: false)
        try await feed(recorder, Take(seconds: 60, picture: .black, audio: false))
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .uhd30)
        XCTAssertEqual(draft.durationMS, 60_000)
        XCTAssertLessThanOrEqual(try size(draft), VideoLimit.ultraBytes)
    }

    func testDarkClipSwitchesAtSixtySeconds() async throws {
        let recorder = try makeRecorder()
        try await feed(recorder, Take(seconds: 61, picture: .black))
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertEqual(draft.durationMS, 61_000, accuracy: 33)
        XCTAssertEqual(try scratch, [draft.url.lastPathComponent])
    }

    func testHDOnlyLensNeverCreates4K() async throws {
        let recorder = try makeRecorder(.hdOnly)
        XCTAssertEqual(try scratch.count, 1)
        try await feed(recorder, Take(seconds: 0.5), source: .hd30)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertEqual(draft.durationMS, 500)
    }

    // MARK: Stopping

    func testStopsAtMaximumAndKeepsClip() async throws {
        let recorder = try makeRecorder(limits: RecordingLimits(ultraBytes: 1_000_000, bytes: 2_000_000))
        let stops = try await feed(recorder, Take(seconds: 20))
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(recorder.soundLost)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertLessThanOrEqual(try size(draft), 2_000_000)
        XCTAssertLessThan(draft.durationMS, 20_000)
        let playable = try await AVURLAsset(url: draft.url).load(.isPlayable)
        XCTAssertTrue(playable)
    }

    // VideoCaptureTests covers a countdown that starts at exactly 30.
    func testReportsRemainingTimeOnlyForLastThirtySeconds() async throws {
        var now = 0.0
        var reports: [(at: Double, left: Int?)] = []
        // Four megabytes is the real margin. At 8 Mb/s this clip lasts about 20 seconds.
        let recorder = try makeRecorder(.hdOnly, audio: false, limits: RecordingLimits(bytes: 24_000_000)) {
            reports.append((now, $0.secondsRemaining))
        }
        let stops = try await feed(recorder, Take(seconds: 60, audio: false, recorded: { now = $0 }), source: .hd30)
        XCTAssertEqual(stops, 1)
        let draft = try await recorder.finish()
        XCTAssertLessThanOrEqual(try size(draft), 24_000_000)
        let length = Double(draft.durationMS) / 1_000

        XCTAssertNil(try XCTUnwrap(reports.first).left)
        let countdown = reports.dropFirst()
        XCTAssertGreaterThanOrEqual(countdown.count, 5)
        XCTAssertGreaterThan(try XCTUnwrap(countdown.first).at, 9, "Too early to know the rate")
        for (at, left) in countdown {
            let left = try XCTUnwrap(left, "A countdown must not disappear once it starts")
            XCTAssertLessThanOrEqual(left, 30)
            XCTAssertEqual(Double(left), length - at, accuracy: 2)
        }
        let values = countdown.compactMap(\.left)
        XCTAssertEqual(values, Set(values).sorted(by: >), "Report only changes, and never climb")
    }

    func testLongestClipStopsBeforeItsFormatLimit() async throws {
        let recorder = try makeRecorder(.hdOnly, audio: false, limits: RecordingLimits(seconds: 3))
        let stops = try await feed(recorder, Take(seconds: 5, picture: .black, audio: false), source: .hd30)
        XCTAssertEqual(stops, 1)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.durationMS, 2_000, "Repeated frames need the last second")
    }

    func testLowSpaceStopsAndKeepsClip() async throws {
        let capacity = Mutex<Int64>(1 << 30)
        let filling = VideoFiles(root: root) { _ in capacity.withLock { $0 } }
        let recorder = try makeRecorder(files: filling)
        let stops = try await feed(recorder, Take(seconds: 20, recorded: { seconds in
            if seconds >= 3 { capacity.withLock { $0 = 50_000_000 } }
        }))
        XCTAssertEqual(stops, 1)
        let draft = try await recorder.finish()
        XCTAssertGreaterThanOrEqual(draft.durationMS, 3_000)
        XCTAssertLessThan(draft.durationMS, 20_000)
        XCTAssertEqual(try scratch, [draft.url.lastPathComponent])
    }

    func testNeedsRoomForAUsefulClipToStart() throws {
        let full = VideoFiles(root: root) { _ in 99_999_999 }
        XCTAssertThrowsError(try makeRecorder(files: full)) {
            XCTAssertEqual($0 as? VideoCaptureError, .insufficientSpace)
        }
        XCTAssertEqual(try scratch, [])
        let enough = try makeRecorder(files: VideoFiles(root: root) { _ in 100_000_000 })
        enough.cancel()
        XCTAssertEqual(try scratch, [])
    }

    // MARK: Late and missing frames

    // Three of four long recordings on the phone lost one frame at this moment.
    func testFrameLostWhen4KIsCancelledKeepsSoundAndPictureAligned() async throws {
        let recorder = try makeRecorder(limits: RecordingLimits(ultraBytes: 6_000_000))
        var lost: Int?
        let stops = try await feed(recorder, Take(seconds: 4, marker: 3, drops: { index in
            guard lost == nil, try self.scratch.count == 1 else { return false }
            lost = index
            return true
        }))
        XCTAssertEqual(stops, 0)
        let missing = try XCTUnwrap(lost, "The 4K file was never cancelled")
        XCTAssertLessThan(missing, 88, "The marker must come after the lost frame")
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertEqual(draft.durationMS, 4_000)
        let found = try await markers(in: draft)
        XCTAssertEqual(found.frames, 120, "The lost frame is filled")
        XCTAssertEqual(found.flash, 3, accuracy: 1.0 / 30)
        XCTAssertEqual(found.tone, 3, accuracy: 1.0 / 30)
    }

    // One percent is far more than a real camera. It fits hours into seconds.
    func testDriftingCameraKeepsSoundAndPictureAligned() async throws {
        for rate in [29.7, 30.3] {
            let recorder = try makeRecorder(.hdOnly)
            try await feed(recorder, Take(seconds: 10, picture: .black, cameraRate: rate, marker: 9), source: .hd30)
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.durationMS, 10_000, accuracy: 34)
            let found = try await markers(in: draft)
            // The first camera frame at or after the tone, moved by at most one slot.
            XCTAssertEqual(found.flash, (9 * rate).rounded(.up) / rate, accuracy: 1.0 / 30)
            XCTAssertEqual(found.tone, 9, accuracy: 0.01)
            draft.discard()
        }
    }

    func testLosingTheCameraDiscardsBothFiles() async throws {
        let recorder = try makeRecorder()
        do {
            try await feed(recorder, Take(seconds: 2, drops: { (30..<39).contains($0) }))
            XCTFail("A 300 ms stall ends the recording")
        } catch {
            XCTAssertEqual(error as? VideoCaptureError, .interrupted)
        }
        recorder.cancel()
        XCTAssertEqual(try scratch, [])
    }

    // The encoders fall behind when the phone is hot or busy.
    func testBusyEncodersCostFramesAndNotTheClip() async throws {
        let recorder = try makeRecorder()
        let ultra = try XCTUnwrap(recorder.ultra)
        let image = try Self.image(.uhd30, luma: 16)
        for index in 0..<60 {
            let deadline = ContinuousClock.now + .seconds(10)
            while !recorder.videoReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            let busy = (30..<42).contains(index)
            for writer in [recorder.hd, ultra] { writer.simulatesBusyVideo = busy }
            do { _ = try recorder.appendVideo(frame(image, at: Double(index) / 30)) }
            catch { return XCTFail("Frame \(index) ended the clip: \(error)") }
            for writer in [recorder.hd, ultra] { writer.simulatesBusyVideo = false }
            _ = try recorder.appendAudio(Self.sound(at: Double(index) / 30, count: 1_600, tone: nil))
        }
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .uhd30)
        XCTAssertEqual(draft.durationMS, 2_000)
    }

    /// Two seconds of sound and picture. `writer` takes no picture from frame `stall` on.
    private func feed(_ recorder: AutomaticRecorder, stalling writer: VideoRecorder, from stall: Int = 30, frames: Int = 60,
                      source: VideoQuality) async throws {
        let image = try Self.image(source, luma: 16)
        for index in 0..<frames {
            let deadline = ContinuousClock.now + .seconds(10)
            while !recorder.videoReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            writer.simulatesBusyVideo = index >= stall
            _ = try recorder.appendVideo(frame(image, at: Double(index) / 30))
            writer.simulatesBusyVideo = false
            _ = try recorder.appendAudio(Self.sound(at: Double(index) / 30, count: 1_600, tone: nil))
        }
    }

    func testA4KFileThatIsBehindLosesToAComplete1080pFile() async throws {
        // A few frames are not worth losing 4K for.
        for (stall, quality, duration) in [(30, VideoQuality.hd30, 2_000), (54, .uhd30, 1_800)] {
            let recorder = try makeRecorder()
            try await feed(recorder, stalling: XCTUnwrap(recorder.ultra), from: stall, source: .uhd30)
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.quality, quality)
            XCTAssertEqual(draft.durationMS, duration)
            draft.discard()
        }
    }

    /// It lacks the end of the clip, but it is all there is. It still has to fit.
    func testA4KFileThatIsBehindIsKeptIf1080pFails() async throws {
        for fits in [true, false] {
            let recorder = try makeRecorder(limits: RecordingLimits(ultraBytes: fits ? VideoLimit.ultraBytes : 1_000))
            // Too short for the check while it records, which would drop 4K before the end.
            try await feed(recorder, stalling: XCTUnwrap(recorder.ultra), from: 6, frames: 14, source: .uhd30)
            XCTAssertNotNil(recorder.ultra)
            recorder.hd.cancel() // As after an error of its writer.
            do {
                let draft = try await recorder.finish()
                XCTAssertTrue(fits)
                XCTAssertEqual(draft.quality, .uhd30)
                XCTAssertEqual(draft.durationMS, 200)
                draft.discard()
            } catch VideoCaptureError.invalid { XCTAssertFalse(fits, "The clip is lost") }
            XCTAssertEqual(try scratch, [])
        }
    }

    /// The sound went on for a second after the last picture.
    func testAnEncoderThatIsBusyUntilTheEndCostsFramesAndNotTheClip() async throws {
        let recorder = try makeRecorder(.hdOnly)
        try await feed(recorder, stalling: recorder.hd, source: .hd30)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.durationMS, 1_000, accuracy: 34)
        let end = try await soundEnd(draft)
        XCTAssertEqual(end, Double(draft.durationMS) / 1_000, accuracy: VideoAudioTiming.packet.seconds)
    }

    /// The camera asks this once a second and when the finger lifts.
    func testABusyEncoderDoesNotLookLikeAStoppedCamera() async throws {
        let recorder = try makeRecorder(.hdOnly, audio: false)
        let image = try Self.image(.hd30, luma: 16)
        recorder.hd.simulatesBusyVideo = true
        _ = try recorder.appendVideo(frame(image, at: 0))
        XCTAssertFalse(recorder.recent(at: .now), "Nothing is recorded yet")
        recorder.hd.simulatesBusyVideo = false
        _ = try recorder.appendVideo(frame(image, at: 1.0 / 30))
        recorder.hd.simulatesBusyVideo = true
        try await Task.sleep(for: .milliseconds(20))
        let before = ContinuousClock.now
        _ = try recorder.appendVideo(frame(image, at: 2.0 / 30))
        XCTAssertTrue(recorder.recent(at: before + .milliseconds(249)))
        // After a stop, a frame says nothing. The next one that is taken ends the clip.
        try await Task.sleep(for: .milliseconds(20))
        let after = ContinuousClock.now
        _ = try recorder.appendVideo(frame(image, at: 1))
        XCTAssertFalse(recorder.recent(at: after + .milliseconds(249)))
        recorder.cancel()
    }

    // MARK: Missing sound

    private func soundEnd(_ draft: VideoDraft) async throws -> Double {
        let tracks = try await AVURLAsset(url: draft.url).loadTracks(withMediaType: .audio)
        return try await XCTUnwrap(tracks.first).load(.timeRange).end.seconds
    }

    // Both files take the same repair. Keep each of them once.
    private let bothFiles = [(RecordingLimits(), VideoQuality.uhd30), (RecordingLimits(ultraBytes: 1_000), .hd30)]

    func testShortSoundGapBecomesSilenceAndStaysAligned() async throws {
        for (limits, quality) in bothFiles {
            for missing in [0.5..<0.55, 0.5..<0.74] {
                let recorder = try makeRecorder(limits: limits)
                let stops = try await feed(recorder, Take(seconds: 1.5, picture: .black, marker: 1, missing: missing))
                XCTAssertEqual(stops, 0)
                let draft = try await recorder.finish()
                XCTAssertEqual(draft.quality, quality)
                XCTAssertEqual(draft.durationMS, 1_500)
                let end = try await soundEnd(draft)
                XCTAssertEqual(end, 1.5, accuracy: 0.022)
                let found = try await markers(in: draft)
                XCTAssertEqual(found.flash, 1, accuracy: 1.0 / 30)
                XCTAssertEqual(found.tone, 1, accuracy: 0.01)
                draft.discard()
            }
        }
    }

    func testMicrophoneThatStopsForGoodEndsOnceAndKeepsClip() async throws {
        for (limits, quality) in bothFiles {
            let recorder = try makeRecorder(limits: limits)
            let stops = try await feed(recorder, Take(seconds: 5, picture: .black, missing: 1..<100))
            XCTAssertEqual(stops, 1)
            XCTAssertTrue(recorder.soundLost)
            // Camera waits for sound in flight, then gives up on it.
            XCTAssertTrue(recorder.waitForAudio(until: nil))
            XCTAssertTrue(recorder.drainTimedOut())
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.quality, quality)
            XCTAssertTrue(draft.hasAudio)
            XCTAssertTrue((1_250...1_500).contains(draft.durationMS), "\(draft.durationMS)")
            let end = try await soundEnd(draft)
            XCTAssertEqual(end, Double(draft.durationMS) / 1_000, accuracy: 0.022)
            _ = try await markers(in: draft)
            draft.discard()
            XCTAssertEqual(try scratch, [])
        }
    }

    // No frame has to notice this one. The first sound to return shows how much is gone.
    func testSoundThatReturnsTooLateEndsOnceAndKeepsClip() async throws {
        let recorder = try makeRecorder()
        let stops = try await feed(recorder, Take(seconds: 5, picture: .black, missing: 1..<1.28))
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(recorder.soundLost)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.durationMS, 1_300, accuracy: 34)
    }

    func testLastSoundThatNeverArrivesBecomesSilence() async throws {
        for (limits, quality) in bothFiles {
            let recorder = try makeRecorder(limits: limits)
            let stops = try await feed(recorder, Take(seconds: 1, picture: .black, missing: 0.9..<1))
            XCTAssertEqual(stops, 0)
            XCTAssertTrue(recorder.waitForAudio(until: time(0.99)))
            XCTAssertTrue(recorder.drainTimedOut())
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.quality, quality)
            XCTAssertEqual(draft.durationMS, 1_000)
            let end = try await soundEnd(draft)
            XCTAssertEqual(end, 0.99, accuracy: 0.002)
            draft.discard()
        }
    }

    // A size limit, low space or a lost microphone has no release time.
    func testEndingWithoutAReleaseKeepsAllOfTheClip() async throws {
        for (limits, quality) in bothFiles {
            for arrives in [true, false] {
                let recorder = try makeRecorder(limits: limits)
                try await feed(recorder, Take(seconds: 0.5, picture: .black, missing: 0.4..<1))
                XCTAssertTrue(recorder.waitForAudio(until: nil))
                XCTAssertTrue(recorder.drainingAudio)
                if arrives {
                    try recorder.appendAudio(Self.sound(at: 0.4, count: 9_600, tone: 0.5))
                    XCTAssertTrue(recorder.audioComplete)
                } else {
                    XCTAssertTrue(recorder.drainTimedOut())
                }
                let draft = try await recorder.finish()
                XCTAssertEqual(draft.quality, quality)
                XCTAssertEqual(draft.durationMS, 500)
                let end = try await soundEnd(draft)
                XCTAssertEqual(end, 0.5, accuracy: 0.002)
                let loudest = try await loudestStoredSound(draft)
                XCTAssertLessThan(loudest, 200, "Kept sound from after the last frame")
                draft.discard()
            }
        }
    }

    // The clip stopped by itself and still waits for its last sound when the finger lifts.
    func testFingerLiftedAfterAnAutomaticStopEndsTheSound() async throws {
        for (limits, quality) in bothFiles {
            for arrives in [true, false] {
                let lifted = Mutex<CMTime?>(nil)
                let recorder = try makeRecorder(limits: limits, released: { lifted.withLock { $0 } })
                try await feed(recorder, Take(seconds: 0.5, picture: .black, missing: 0.4..<1))
                XCTAssertTrue(recorder.waitForAudio(until: nil))
                try recorder.appendAudio(Self.sound(at: 0.4, count: 1_920, tone: nil))
                lifted.withLock { $0 = time(0.46) }
                if arrives {
                    // Everything from 460 ms on was heard after the finger lifted.
                    try recorder.appendAudio(Self.sound(at: 0.44, count: 9_600, tone: 0.46))
                    XCTAssertTrue(recorder.audioComplete)
                } else {
                    XCTAssertTrue(recorder.drainTimedOut())
                }
                let draft = try await recorder.finish()
                XCTAssertEqual(draft.quality, quality)
                XCTAssertEqual(draft.durationMS, 460, accuracy: 1)
                let loudest = try await loudestStoredSound(draft)
                XCTAssertLessThan(loudest, 200, "Kept sound from after the finger lifted")
                draft.discard()
            }
        }
    }

    func testReleaseIsOnlyAskedForWhileWaitingForTheLastSound() async throws {
        let asked = Mutex(0)
        let recorder = try makeRecorder(.hdOnly, released: {
            asked.withLock { $0 += 1 }
            return nil
        })
        try await feed(recorder, Take(seconds: 0.5, picture: .black, missing: 0.4..<1), source: .hd30)
        XCTAssertEqual(asked.withLock { $0 }, 0)
        XCTAssertTrue(recorder.waitForAudio(until: nil))
        try recorder.appendAudio(Self.sound(at: 0.4, count: 9_600, tone: 0.5))
        XCTAssertEqual(asked.withLock { $0 }, 1)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.durationMS, 500, "No release keeps the whole clip")
    }

    func testSoundThatNeverStartsStillFails() async throws {
        let recorder = try makeRecorder()
        let stops = try await feed(recorder, Take(seconds: 0.5, picture: .black, missing: 0..<100))
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(recorder.waitForAudio(until: time(0.49)))
        XCTAssertFalse(recorder.drainTimedOut())
        do {
            _ = try await recorder.finish()
            XCTFail("Requested sound never arrived")
        } catch { XCTAssertEqual(error as? VideoCaptureError, .invalid) }
        XCTAssertEqual(try scratch, [])
    }

    // Each file needs to know where its sound ends, whichever one is kept.
    func testReleaseAtStartOfLastFrameEndsSoundInBothFiles() async throws {
        for (limits, quality) in bothFiles {
            let recorder = try makeRecorder(limits: limits)
            // The last frame starts at 167 ms. Sound has only reached 133 ms.
            try await feed(recorder, Take(seconds: 0.2, picture: .black, missing: (4.0 / 30)..<1))
            XCTAssertTrue(recorder.waitForAudio(until: time(0.17)))
            // Everything from 170 ms on was heard after the finger lifted.
            try recorder.appendAudio(Self.sound(at: 4.0 / 30, count: 3_200, tone: 0.17))
            XCTAssertTrue(recorder.audioComplete)
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.quality, quality)
            XCTAssertEqual(draft.durationMS, 170, accuracy: 1)
            let end = try await soundEnd(draft)
            XCTAssertLessThanOrEqual(end, 0.171)
            let found = try await markers(in: draft)
            XCTAssertTrue(found.tone.isNaN)
            draft.discard()
        }
    }

    /// Decodes every packet in the file. A player skips sound past the clip's end, but it is still sent.
    private func loudestStoredSound(_ draft: VideoDraft) async throws -> Int {
        let tracks = try await AVURLAsset(url: draft.url).loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let aac = AVAudioFormat(cmAudioFormatDescription: try XCTUnwrap(formats.first))
        let pcm = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true))
        let file = try Data(contentsOf: draft.url)
        let cursor = try XCTUnwrap(track.makeSampleCursorAtFirstSampleInDecodeOrder())
        var packets: [Data] = []
        repeat {
            let range = cursor.currentSampleStorageRange
            packets.append(file.subdata(in: Int(range.offset)..<Int(range.offset + range.length)))
        } while cursor.stepInDecodeOrder(byCount: 1) == 1

        let converter = try XCTUnwrap(AVAudioConverter(from: aac, to: pcm))
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount((packets.count + 4) * 1_024)))
        var next = 0
        var failure: NSError?
        converter.convert(to: output, error: &failure) { _, status in
            guard next < packets.count else {
                status.pointee = .endOfStream
                return nil
            }
            let packet = packets[next]
            next += 1
            let input = AVAudioCompressedBuffer(format: aac, packetCapacity: 1, maximumPacketSize: packet.count)
            packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
            input.byteLength = UInt32(packet.count)
            input.packetCount = 1
            input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                             mDataByteSize: UInt32(packet.count))
            status.pointee = .haveData
            return input
        }
        XCTAssertNil(failure)
        XCTAssertEqual(next, packets.count)
        let samples = UnsafeBufferPointer(start: try XCTUnwrap(output.int16ChannelData)[0], count: Int(output.frameLength))
        return samples.map { abs(Int($0)) }.max() ?? 0
    }

    // Both files get the same sound. One may have all it needs while the other still waits.
    func testNoFileStoresSoundFromAfterTheRelease() async throws {
        enum Missing { case ultra, hd, nobody }
        let missing: [(Missing, RecordingLimits, VideoQuality)] = [
            (.ultra, .init(), .uhd30), (.hd, .init(ultraBytes: 1_000), .hd30),
            (.nobody, .init(), .uhd30), (.nobody, .init(ultraBytes: 1_000), .hd30)
        ]
        for (file, limits, quality) in missing {
            let recorder = try makeRecorder(limits: limits)
            try await feed(recorder, Take(seconds: 0.2, picture: .black))
            // One encoder was too busy for the last frame.
            let last = try frame(Self.image(.uhd30, luma: 16), at: 0.2)
            switch file {
            case .ultra: try recorder.hd.appendVideo(last)
            case .hd: try XCTUnwrap(recorder.ultra).appendVideo(last)
            case .nobody: break
            }
            XCTAssertEqual(recorder.waitForAudio(until: time(0.2145)), file != .nobody)
            for part in 0..<3 {
                try recorder.appendAudio(Self.sound(at: 0.2 + Double(part) / 30, count: 1_600, tone: 0.2145))
            }
            XCTAssertTrue(recorder.audioComplete)
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.quality, quality)
            XCTAssertEqual(draft.durationMS, 200)
            let loudest = try await loudestStoredSound(draft)
            XCTAssertLessThan(loudest, 200, "\(file) missed the last frame, kept \(quality)")
            draft.discard()
        }
    }

    // The camera stops at the release, so neither happens unless the clocks disagree.
    func testReleaseBeforeTheLastFramesStillEndsTheSound() async throws {
        for (limits, quality) in bothFiles {
            let recorder = try makeRecorder(limits: limits)
            try await feed(recorder, Take(seconds: 0.3, picture: .black, missing: 0.1..<1))
            XCTAssertTrue(recorder.waitForAudio(until: time(0.15)))
            try recorder.appendAudio(Self.sound(at: 0.1, count: 9_600, tone: 0.15))
            XCTAssertTrue(recorder.audioComplete)
            let draft = try await recorder.finish()
            XCTAssertEqual(draft.quality, quality)
            XCTAssertEqual(draft.durationMS, 150, accuracy: 1)
            let loudest = try await loudestStoredSound(draft)
            XCTAssertLessThan(loudest, 200)
            draft.discard()
        }
        let recorder = try makeRecorder()
        try await feed(recorder, Take(seconds: 0.2, picture: .black))
        XCTAssertFalse(recorder.waitForAudio(until: time(-0.1)))
        do {
            _ = try await recorder.finish()
            XCTFail("Nothing was recorded before the release")
        } catch { XCTAssertEqual(error as? VideoCaptureError, .invalid) }
        XCTAssertEqual(try scratch, [])
    }

    func testStoredSoundCheckHearsTheWholeFile() async throws {
        let recorder = try makeRecorder(.hdOnly)
        try await feed(recorder, Take(seconds: 0.5, picture: .black, marker: 0.45), source: .hd30)
        let loudest = try await loudestStoredSound(recorder.finish())
        XCTAssertGreaterThan(loudest, 8_000)
    }

    func testOnly4KWaitingForSoundIsDropped() async throws {
        let recorder = try makeRecorder()
        try await feed(recorder, Take(seconds: 0.2, picture: .black))
        // 1080p can miss a frame that 4K still took.
        try XCTUnwrap(recorder.ultra).appendVideo(frame(Self.image(.uhd30, luma: 16), at: 0.2))
        XCTAssertTrue(recorder.waitForAudio(until: time(0.233)))
        XCTAssertTrue(recorder.drainTimedOut())
        XCTAssertEqual(try scratch.count, 1)
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
        XCTAssertEqual(draft.durationMS, 200)
    }

    // MARK: Without 4K

    func testRecords1080pAloneIf4KCannotStart() async throws {
        let asked = Mutex(0)
        let tight = VideoFiles(root: root) { _ in
            asked.withLock { count in
                count += 1
                return count == 2 ? 0 : 1 << 30
            }
        }
        let recorder = try makeRecorder(files: tight)
        XCTAssertEqual(try scratch.count, 1)
        try await feed(recorder, Take(seconds: 0.5, picture: .black))
        let draft = try await recorder.finish()
        XCTAssertEqual(draft.quality, .hd30)
    }

    func testUnknownFreeSpaceIsAskedAgain() async throws {
        let answers = Mutex<Int64?>(1 << 30)
        let asked = Mutex(0)
        let files = VideoFiles(root: root) { _ in
            guard let bytes = answers.withLock({ $0 }) else {
                asked.withLock { $0 += 1 }
                throw CocoaError(.fileReadUnknown)
            }
            return bytes
        }
        let recorder = try makeRecorder(.hdOnly, files: files)
        answers.withLock { $0 = nil }
        let stops = try await feed(recorder, Take(seconds: 10, picture: .black, recorded: { seconds in
            if seconds >= 5 { answers.withLock { $0 = 0 } }
        }), source: .hd30)
        XCTAssertGreaterThan(asked.withLock { $0 }, 1)
        XCTAssertEqual(stops, 1, "A real answer still counts")
        let draft = try await recorder.finish()
        XCTAssertGreaterThanOrEqual(draft.durationMS, 5_000)
    }

    // MARK: Cleanup

    func testCancelAndUnusableRecordingsRemoveBothFiles() async throws {
        let cancelled = try makeRecorder()
        XCTAssertEqual(try scratch.count, 2)
        try await feed(cancelled, Take(seconds: 0.5))
        cancelled.cancel()
        cancelled.cancel()
        XCTAssertEqual(try scratch, [])

        let empty = try makeRecorder()
        do {
            _ = try await empty.finish()
            XCTFail("No frames were delivered")
        } catch {}
        XCTAssertEqual(try scratch, [])

        do {
            let abandoned = try makeRecorder()
            try await feed(abandoned, Take(seconds: 0.2))
        }
        XCTAssertEqual(try scratch, [])
    }

    func testCancelledFinishRemovesBothFiles() async throws {
        let recorder = try makeRecorder()
        try await feed(recorder, Take(seconds: 1))
        nonisolated(unsafe) let taken = recorder
        let finishing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await taken.finish()
        }
        do {
            _ = try await finishing.value
            XCTFail("The app went to the background")
        } catch {}
        XCTAssertEqual(try scratch, [])
    }

    // iOS can suspend the app right after it leaves, so removal cannot wait for the writer.
    func testCancellingWhileAFileIsWrittenRemovesBothAtOnce() async throws {
        let recorder = try makeRecorder()
        try await feed(recorder, Take(seconds: 2))
        let ultra = try XCTUnwrap(recorder.ultra)
        // An input stops being ready while it is busy and for good once finishing begins.
        let deadline = ContinuousClock.now + .seconds(20)
        while !ultra.videoReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(ultra.videoReady)
        nonisolated(unsafe) let taken = recorder
        let finishing = Task { try await taken.finish() }
        while ultra.videoReady, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(ultra.videoReady)
        XCTAssertEqual(try scratch.count, 2)
        finishing.cancel()
        XCTAssertEqual(try scratch, [])
        _ = await finishing.result
        XCTAssertEqual(try scratch, [])
    }
}
