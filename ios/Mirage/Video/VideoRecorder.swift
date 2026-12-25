@preconcurrency import AVFoundation
import Synchronization
import VideoToolbox

/// Publish the finger lift synchronously to callbacks that were already
/// queued before the main actor scheduled the finishing task.
final class VideoRelease: Sendable {
    private let latest = Mutex<(id: UUID, time: CMTime)?>(nil)

    func mark(_ id: UUID, at time: CMTime = CMClock.hostTimeClock.time) {
        latest.withLock { if $0?.id != id { $0 = (id, time) } }
    }

    func time(for id: UUID) -> CMTime? {
        latest.withLock { $0?.id == id ? $0?.time : nil }
    }
}

enum VideoAudioTiming {
    // Only the first microphone callback gets time to start up. A release
    // can land inside one AAC-LC packet (1,024 samples at 48 kHz).
    static let startup = CMTime(value: 150, timescale: 1_000)
    static let sampleRate: Int32 = 48_000
    static let packet = CMTime(value: 1_024, timescale: sampleRate)
    /// The file stores whole samples, so its sound can end up to two samples early. Stay that far inside the packet.
    static let tail = packet - CMTime(value: 2, timescale: sampleRate)
    /// Sound cut at the release also ends up to one microphone sample early. The slowest microphones use 8 kHz.
    static let releaseTail = tail - CMTime(value: 1, timescale: 8_000)
    /// Fill missing sound up to this long with silence. Longer means the microphone is gone.
    static let maximumGap = CMTime(value: 250, timescale: 1_000)
    /// How late sound can arrive while the microphone still works.
    static let delivery = CMTime(value: 150, timescale: 1_000)
}

extension VideoQuality {
    var frameInterval: CMTime { CMTime(value: 1, timescale: Int32(fps)) }
    var dimensions: CMVideoDimensions { CMVideoDimensions(width: Int32(width), height: Int32(height)) }

    /// How every clip is encoded. A copy with text in it stands upright.
    func encoding(width: Int, height: Int) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel
            ] as [String: Any]
        ]
    }

    func supports(width: Int, height: Int, rates: ClosedRange<Double>, encoder: @autoclosure () -> Bool) -> Bool {
        self.width == width && self.height == height && rates.contains(Double(fps)) && encoder()
    }

    func format(on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        // Probe the encoder only once if several formats on the lens match.
        lazy var available = canEncode()
        return device.formats.first { format in
            let size = format.formatDescription.dimensions
            guard format.supportedColorSpaces.contains(.sRGB),
                  !format.unsupportedCaptureOutputClasses.contains(where: { $0 == AVCaptureVideoDataOutput.self })
            else { return false }
            return format.videoSupportedFrameRateRanges.contains {
                supports(width: Int(size.width), height: Int(size.height),
                         rates: $0.minFrameRate...$0.maxFrameRate, encoder: available)
            }
        }
    }

    private func canEncode() -> Bool {
        var encoder: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                         codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
                                         refcon: nil, compressionSessionOut: &encoder) == noErr, let encoder else { return false }
        defer { VTCompressionSessionInvalidate(encoder) }
        let settings = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel
        ] as CFDictionary
        return VTSessionSetProperties(encoder, propertyDictionary: settings) == noErr &&
            VTCompressionSessionPrepareToEncodeFrames(encoder) == noErr
    }
}

/// Writes one file. Owned by the capture queue until detached for finishing. The delegate
/// appends directly so the application never builds a queue of sample buffers.
final class VideoRecorder {
    // Room for a useful clip and its sealed copy.
    static let minimumSpace = 100_000_000

    private let files: VideoFiles
    private let quality: VideoQuality
    private let source: CMVideoDimensions
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private var clock: FrameClock
    private var lastImage: CVPixelBuffer?
    private var lastFrame: ContinuousClock.Instant?
    private var audioFormat: CMAudioFormatDescription?
    private(set) var audioEnd: CMTime?
    private var audioCutoff: CMTime?
    private var ownsFile = true
    /// The microphone stopped. End the clip and keep it.
    private(set) var soundLost = false
    private var first: CMTime? { clock.origin }
    var frames: Int { clock.frames }
    var hasStarted: Bool { first != nil }
    var hasSound: Bool { audioEnd != nil }
    #if DEBUG
    /// Tests cannot make a real writer busy on demand.
    var simulatesBusyVideo = false
    var simulatesBusyAudio = false
    #endif
    var videoReady: Bool {
        #if DEBUG
        if simulatesBusyVideo { return false }
        #endif
        return writer.status == .writing && video.isReadyForMoreMediaData
    }
    var audioReady: Bool {
        #if DEBUG
        if simulatesBusyAudio { return false }
        #endif
        return audio?.isReadyForMoreMediaData ?? true
    }
    var drainingAudio: Bool { audioCutoff != nil }

    var url: URL { writer.outputURL }

    // Read the attributes each time. A URL caches its resource values.
    var bytes: Int {
        (try? FileManager.default.attributesOfItem(atPath: writer.outputURL.path)[.size] as? Int) ?? 0
    }

    /// The camera can lose a frame, but not stop.
    func recent(at time: ContinuousClock.Instant) -> Bool {
        guard let lastFrame else { return false }
        return lastFrame.duration(to: time) < .milliseconds(250)
    }

    private var duration: CMTime {
        guard let first, let audioCutoff, first + clock.duration - audioCutoff > VideoAudioTiming.releaseTail
        else { return clock.duration }
        // A release near the start of the last frame can only use the
        // portion before the finger lifted. Keep the frame timestamps.
        return audioCutoff - first
    }

    var audioComplete: Bool {
        guard audio != nil else { return true }
        guard let first, let audioEnd else { return false }
        return first + duration - audioEnd <= VideoAudioTiming.tail
    }

    // A 30 fps frame extends 33 ms past its timestamp, longer than the
    // allowed AAC tail. Freeze video while in-flight microphone data arrives.
    // Set the cutoff even if nothing is missing. Another file may still wait,
    // and both get the same sound. Without a release, keep the whole clip.
    func waitForAudio(until release: CMTime?) -> Bool {
        guard audio != nil, let first else { return false }
        let end = first + clock.duration, release = release ?? end
        guard release.isNumeric else { return false }
        audioCutoff = min(end, release)
        return !audioComplete
    }

    /// Frames of another size are scaled while encoding.
    init(files: VideoFiles, quality: VideoQuality, source: CMVideoDimensions? = nil, audio: Bool,
         angle: CGFloat, front: Bool) throws {
        self.files = files
        self.quality = quality
        self.source = source ?? quality.dimensions
        clock = FrameClock(fps: quality.fps)
        let url: URL
        do { url = try files.newRecording(reserving: Self.minimumSpace) }
        catch CocoaError.fileWriteOutOfSpace { throw VideoCaptureError.insufficientSpace }
        var initialized = false
        defer { if !initialized { try? FileManager.default.removeItem(at: url) } }
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.directoryForTemporaryFiles = files.scratch
        writer.metadata = []
        var settings = quality.encoding(width: quality.width, height: quality.height)
        if Int(self.source.width) != quality.width { settings[AVVideoScalingModeKey] = AVVideoScalingModeResizeAspectFill }
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw VideoCaptureError.unsupported }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        video.mediaTimeScale = 60_000
        video.metadata = []
        // Write exact quarter-turn coefficients. MP4 stores the display
        // matrix in fixed point, which cannot represent sin(π) round-off.
        let radians = (angle / 90).rounded() * .pi / 2
        let x = cos(radians).rounded(), y = sin(radians).rounded()
        let rotation = CGAffineTransform(a: x, b: y, c: -y, d: x, tx: 0, ty: 0)
        let oriented = front ? rotation.concatenating(CGAffineTransform(scaleX: -1, y: 1)) : rotation
        let bounds = CGRect(x: 0, y: 0, width: quality.width, height: quality.height).applying(oriented)
        video.transform = oriented.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw VideoCaptureError.unsupported }
        writer.add(video)
        if audio {
            let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: VideoAudioTiming.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: VideoQuality.audioBitRate
            ])
            sound.expectsMediaDataInRealTime = true
            sound.metadata = []
            guard writer.canAdd(sound) else { throw VideoCaptureError.microphone }
            writer.add(sound)
            self.audio = sound
        } else {
            self.audio = nil
        }
        guard writer.startWriting() else { throw VideoCaptureError.invalid }
        try ProtectedFiles.protect(url)
        initialized = true
    }

    deinit { if ownsFile { cancel() } }

    func cancel() {
        guard ownsFile else { return }
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: writer.outputURL)
        ownsFile = false
    }

    private func invalidate() -> VideoCaptureError {
        cancel()
        return .invalid
    }

    func appendVideo(_ sample: CMSampleBuffer) throws {
        guard !drainingAudio else { return }
        guard writer.status == .writing, sample.dataReadiness == .ready,
              let image = sample.imageBuffer, CVPixelBufferGetWidth(image) == source.width,
              CVPixelBufferGetHeight(image) == source.height else { throw invalidate() }
        // Only the picture shows that a silent microphone is gone.
        if let audioEnd, sample.presentationTimeStamp - audioEnd > VideoAudioTiming.maximumGap + VideoAudioTiming.delivery {
            soundLost = true
        }
        // A busy encoder loses this frame the way a busy camera would. The next one fills its slot.
        // However long that lasts, the camera hasn't stopped.
        guard videoReady else {
            if clock.skip(sample.presentationTimeStamp) { lastFrame = .now }
            return
        }
        let started = hasStarted
        switch clock.accept(sample.presentationTimeStamp) {
        case .gap:
            cancel()
            throw VideoCaptureError.interrupted
        case .skip: break
        case .write(let repeats):
            guard let first else { throw invalidate() }
            if !started { writer.startSession(atSourceTime: first) }
            // Write exact slot times, so the file has a constant frame rate.
            let slots = clock.frames
            for slot in slots - 1 - repeats..<slots {
                guard videoReady else {
                    clock.giveBack(slots - slot)
                    break
                }
                let time = first + CMTime(value: Int64(slot), timescale: Int32(quality.fps))
                guard pixels.append(slot < slots - 1 ? lastImage ?? image : image, withPresentationTime: time)
                else { throw invalidate() }
            }
            lastImage = image
        }
        lastFrame = .now
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        guard let audio, let first else { return }
        guard writer.status == .writing else { throw invalidate() }
        let start = sample.presentationTimeStamp
        // An unusable buffer is the same as a missing one. The writer fails if the format changes.
        guard start.isNumeric, sample.duration.isNumeric, sample.duration > .zero, sample.numSamples > 0,
              sample.dataReadiness == .ready, let format = sample.formatDescription,
              audioFormat.map({
                  CMAudioFormatDescriptionEqual($0, otherFormatDescription: format,
                                                equalityMask: kCMAudioFormatDescriptionMask_StreamBasicDescription,
                                                equalityMaskOut: nil)
              }) ?? true
        else { return }
        if audioEnd == nil, start < first { return }
        let cutoff = audioCutoff ?? first + CMTime(value: Int64(quality.maximumDurationMS), timescale: 1_000)
        guard start < cutoff else { return }
        let period = sample.duration.seconds / Double(sample.numSamples)
        var range = 0..<sample.numSamples
        if let audioEnd {
            // Allow one input PCM sample of timestamp rounding.
            let gap = start - audioEnd
            if gap > VideoAudioTiming.maximumGap {
                soundLost = true
                return
            }
            if gap.seconds > period {
                guard try appendSilence(until: start) else { return }
            } else if gap.seconds < -period {
                range = min(range.upperBound, Int((-gap.seconds / period).rounded()))..<range.upperBound
            }
        } else if start - first > VideoAudioTiming.startup {
            throw invalidate()
        }
        // Trim the PCM itself so the file never contains post-release sound,
        // even in an AAC packet straddling the end of the session.
        if start + sample.duration > cutoff {
            range = range.lowerBound..<max(range.lowerBound, Int((cutoff - start).seconds / period))
        }
        // A busy writer loses this buffer. The next one fills the gap.
        guard !range.isEmpty, audioReady else { return }
        var input = sample
        if range.count < sample.numSamples {
            do { input = try CMSampleBuffer(copying: sample, forRange: range) }
            catch { throw invalidate() }
        }
        guard audio.append(input) else { throw invalidate() }
        audioFormat = format
        audioEnd = input.presentationTimeStamp + input.duration
    }

    /// Keeps later sound in time with the picture. Returns false while the writer is busy.
    private func appendSilence(until end: CMTime) throws -> Bool {
        guard let audio, let audioEnd, let audioFormat, let layout = audioFormat.audioStreamBasicDescription
        else { throw invalidate() }
        let count = Int(((end - audioEnd).seconds * layout.mSampleRate).rounded())
        guard count > 0 else { return true }
        guard audioReady else { return false }
        let planes = layout.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? 1 : Int(layout.mChannelsPerFrame)
        do {
            // Zero is silence in every PCM format a microphone uses.
            let data = try CMBlockBuffer(length: count * Int(layout.mBytesPerFrame) * planes, flags: .assureMemoryNow)
            try data.fillDataBytes(with: 0)
            let silence = try CMSampleBuffer(dataBuffer: data, formatDescription: audioFormat, numSamples: count,
                                             presentationTimeStamp: audioEnd, packetDescriptions: [])
            guard writer.status == .writing, audio.append(silence) else { throw VideoCaptureError.invalid }
            self.audioEnd = audioEnd + silence.duration
            return true
        } catch { throw invalidate() }
    }

    // The last sound can be lost or still on its way when the clip has to end.
    private func completeSound() async throws {
        guard let first else { return }
        let end = min(first + duration, audioCutoff ?? .positiveInfinity)
        let deadline = ContinuousClock.now + .seconds(2)
        while try !audioComplete && !appendSilence(until: end) {
            guard ContinuousClock.now < deadline else { throw VideoCaptureError.invalid }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func finish() async throws -> VideoDraft {
        defer { if ownsFile { cancel() } }
        try Task.checkCancellation()
        guard let first, frames > 0, duration > .zero, writer.status == .writing, audio == nil || hasSound
        else { throw VideoCaptureError.invalid }
        let end = first + duration
        try await completeSound()
        writer.endSession(atSourceTime: end)
        video.markAsFinished()
        audio?.markAsFinished()
        let url = writer.outputURL
        await withTaskCancellationHandler {
            await writer.finishWriting()
        } onCancel: { try? FileManager.default.removeItem(at: url) }
        try Task.checkCancellation()
        guard writer.status == .completed else { throw VideoCaptureError.invalid }
        let draft = try await VideoDraft.validated(files: files, url: writer.outputURL, quality: quality,
                                                   audio: audio != nil, duration: duration, transform: video.transform)
        ownsFile = false
        return draft
    }
}
