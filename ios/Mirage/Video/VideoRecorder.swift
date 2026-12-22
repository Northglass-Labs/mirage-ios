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
}

extension VideoQuality {
    var frameInterval: CMTime { CMTime(value: 1, timescale: Int32(fps)) }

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

/// The frame count sets the encoded duration. The camera's wall deadline
/// also rejects a stalled stream, even if it stopped close to the cap.
struct VideoCaptureLimit {
    static let seconds = VideoDescriptor.maximumDurationMS / 1_000
    let quality: VideoQuality
    private(set) var frames = 0
    private var lastFrame: ContinuousClock.Instant?

    init(quality: VideoQuality) { self.quality = quality }

    var atLimit: Bool { frames >= quality.fps * Self.seconds }
    var duration: CMTime { CMTime(value: Int64(frames), timescale: Int32(quality.fps)) }

    mutating func recordFrame(at time: ContinuousClock.Instant) {
        frames += 1
        lastFrame = time
    }

    func recent(at time: ContinuousClock.Instant) -> Bool {
        guard let lastFrame else { return false }
        return lastFrame.duration(to: time) < .milliseconds(250)
    }

    func deadlineError(at time: ContinuousClock.Instant) -> VideoCaptureError? {
        recent(at: time) && duration.seconds >= Double(Self.seconds) - 0.5 ? nil : .interrupted
    }
}

/// Owned by the capture queue until detached for finishing. The delegate
/// appends directly so the application never builds a queue of sample buffers.
final class VideoRecorder {
    private let files: VideoFiles
    private let quality: VideoQuality
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private var first: CMTime?
    private var audioEnd: CMTime?
    private var audioCutoff: CMTime?
    private(set) var limit: VideoCaptureLimit
    private var ownsFile = true
    var hasStarted: Bool { first != nil }
    var videoReady: Bool { writer.status == .writing && video.isReadyForMoreMediaData }
    var audioReady: Bool { audio?.isReadyForMoreMediaData ?? true }
    var drainingAudio: Bool { audioCutoff != nil }

    private var duration: CMTime {
        guard let first, let audioCutoff, first + limit.duration - audioCutoff > VideoAudioTiming.packet
        else { return limit.duration }
        // A release near the start of the last frame can only use the
        // portion before the finger lifted. Keep the frame timestamps.
        return audioCutoff - first
    }

    var audioComplete: Bool {
        guard audio != nil else { return true }
        guard let first, let audioEnd else { return false }
        return first + duration - audioEnd <= VideoAudioTiming.packet
    }

    // A 30 fps frame extends 33 ms past its timestamp, longer than the
    // allowed AAC tail. Freeze video while in-flight microphone data arrives.
    func waitForAudio(until release: CMTime) -> Bool {
        guard !audioComplete, let first, release.isNumeric else { return false }
        let end = first + limit.duration
        guard release > end - quality.frameInterval else { return false }
        audioCutoff = min(end, release)
        return !audioComplete
    }

    init(files: VideoFiles, quality: VideoQuality, audio: Bool, angle: CGFloat, front: Bool) throws {
        self.files = files
        self.quality = quality
        limit = VideoCaptureLimit(quality: quality)
        let rate = quality.bitRate + (audio ? VideoQuality.audioBitRate : 0)
        // A full minute plus container/rate headroom and space for the sealed copy.
        let budget = rate * VideoCaptureLimit.seconds / 8
        let url: URL
        do { url = try files.newRecording(reserving: 2 * (budget + budget / 5)) }
        catch CocoaError.fileWriteOutOfSpace { throw VideoCaptureError.insufficientSpace }
        var initialized = false
        defer { if !initialized { try? FileManager.default.removeItem(at: url) } }
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.directoryForTemporaryFiles = files.scratch
        writer.metadata = []
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: quality.width,
            AVVideoHeightKey: quality.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: quality.bitRate,
                AVVideoExpectedSourceFrameRateKey: quality.fps,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel
            ] as [String: Any]
        ]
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

    @discardableResult
    func appendVideo(_ sample: CMSampleBuffer) throws -> Bool {
        guard !drainingAudio else { return false }
        guard !limit.atLimit, writer.status == .writing, sample.dataReadiness == .ready,
              let image = sample.imageBuffer, CVPixelBufferGetWidth(image) == quality.width,
              CVPixelBufferGetHeight(image) == quality.height,
              sample.presentationTimeStamp.isNumeric else { throw invalidate() }
        let timestamp = sample.presentationTimeStamp
        let origin = first ?? timestamp
        if first == nil {
            writer.startSession(atSourceTime: origin)
            first = origin
        }
        // Emit clean frame times. Reject timing discontinuities instead of
        // speeding up a truncated recording or silently changing the rate.
        let expected = origin + limit.duration
        guard abs((timestamp - expected).seconds) < quality.frameInterval.seconds,
              videoReady, pixels.append(image, withPresentationTime: expected)
        else { throw invalidate() }
        limit.recordFrame(at: .now)
        if limit.frames % quality.fps == 0 {
            let bytes = try? writer.outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if let bytes, bytes > VideoParts.maximumClearSize {
                cancel()
                throw VideoCaptureError.tooLarge
            }
        }
        return limit.atLimit
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        guard let audio, let first else { return }
        let start = sample.presentationTimeStamp
        guard start.isNumeric, sample.duration.isNumeric, sample.duration > .zero, sample.numSamples > 0
        else { throw invalidate() }
        if audioEnd == nil, start < first { return }
        let cutoff = audioCutoff ?? first + CMTime(value: Int64(VideoCaptureLimit.seconds), timescale: 1)
        guard start < cutoff else { return }
        if let audioEnd {
            // Allow one input PCM sample of timestamp rounding, never a lost buffer.
            let period = sample.duration.seconds / Double(sample.numSamples)
            guard abs((start - audioEnd).seconds) <= period else { throw invalidate() }
        } else if start - first > VideoAudioTiming.startup {
            throw invalidate()
        }
        // Trim the PCM itself so the file never contains post-release sound,
        // even in an AAC packet straddling the end of the session.
        var input = sample
        if start + sample.duration > cutoff {
            let fraction = (cutoff - start).seconds / sample.duration.seconds
            let count = Int(Double(sample.numSamples) * fraction)
            guard count > 0 else { return }
            do { input = try CMSampleBuffer(copying: sample, forRange: 0..<count) }
            catch { throw invalidate() }
        }
        guard writer.status == .writing, input.dataReadiness == .ready,
              audioReady, audio.append(input) else { throw invalidate() }
        audioEnd = start + input.duration
    }

    func finish() async throws -> VideoDraft {
        defer { if ownsFile { cancel() } }
        try Task.checkCancellation()
        guard let first, limit.frames > 0, writer.status == .writing else { throw VideoCaptureError.invalid }
        let end = first + duration
        guard audioComplete else { throw VideoCaptureError.invalid }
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
