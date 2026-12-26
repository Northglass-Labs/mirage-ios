@preconcurrency import AVFoundation

final class VideoDraft: Sendable {
    let url: URL
    let quality: VideoQuality
    let hasAudio: Bool
    let durationMS: Int
    /// The size of the picture as it was held.
    let picture: CGSize
    private let files: VideoFiles

    private init(files: VideoFiles, url: URL, quality: VideoQuality, hasAudio: Bool, durationMS: Int,
                 picture: CGSize) {
        self.files = files
        self.url = url
        self.quality = quality
        self.hasAudio = hasAudio
        self.durationMS = durationMS
        self.picture = picture
    }

    /// A clip that was sealed as it is, in the clear again.
    convenience init(_ video: SealedVideo, _ clip: KeptShot.Clip, in files: VideoFiles) throws {
        let clear = try files.newRecording(reserving: video.manifest.validate() + 10_000_000)
        do { try files.unseal(video, to: clear) } catch {
            try? FileManager.default.removeItem(at: clear)
            throw error
        }
        self.init(files: files, url: clear, quality: clip.quality, hasAudio: clip.hasAudio, durationMS: clip.durationMS,
                  picture: clip.picture)
    }

    deinit { discard() }

    var metadata: VideoMetadata { VideoMetadata(quality: quality, durationMS: durationMS, hasAudio: hasAudio) }

    var bytes: Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }

    /// The first frame, small, with what was added to it.
    func preview(marks: SnapMarks) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        return try PhotoCodec.preview(of: try await generator.image(at: .zero).image, marks: marks)
    }

    func discard() { try? FileManager.default.removeItem(at: url) }

    static func checkBounds(bytes: Int, duration: CMTime, quality: VideoQuality) throws {
        guard bytes <= VideoLimit.bytes else { throw VideoCaptureError.tooLarge }
        guard bytes > 0, duration.isNumeric, duration > .zero,
              duration <= CMTime(value: Int64(quality.maximumDurationMS), timescale: 1000)
        else { throw VideoCaptureError.invalid }
    }

    /// Called only on local writer/export output. A complete file must match the
    /// frame interval, end time and tracks that were actually submitted.
    static func validated(files: VideoFiles, url: URL, quality: VideoQuality, audio: Bool,
                          duration: CMTime, transform: CGAffineTransform) async throws -> VideoDraft {
        try Task.checkCancellation()
        try ProtectedFiles.protect(url)
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try checkBounds(bytes: bytes, duration: duration, quality: quality)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let (playable, length, tracks) = try await asset.load(.isPlayable, .duration, .tracks)
        try checkBounds(bytes: bytes, duration: length, quality: quality)
        guard playable, tracks.count == (audio ? 2 : 1),
              let video = tracks.first(where: { $0.mediaType == .video }),
              abs((length - duration).seconds) < 0.002 else { throw VideoCaptureError.invalid }
        let (formats, rate, range, stored, orientation) = try await video.load(
            .formatDescriptions, .nominalFrameRate, .timeRange, .naturalSize, .preferredTransform
        )
        guard formats.count == 1, let format = formats.first, format.mediaSubType == .hevc,
              format.dimensions.width == quality.width, format.dimensions.height == quality.height,
              CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                as? String == AVVideoTransferFunction_ITU_R_709_2,
              abs(rate - Float(quality.fps)) < 0.1, orientation == transform,
              range.start == .zero, abs((range.duration - duration).seconds) < 0.002
        else { throw VideoCaptureError.invalid }
        if audio {
            guard let sound = tracks.first(where: { $0.mediaType == .audio }) else { throw VideoCaptureError.invalid }
            let (descriptions, timing) = try await sound.load(.formatDescriptions, .timeRange)
            guard descriptions.count == 1, descriptions.first?.mediaSubType.rawValue == kAudioFormatMPEG4AAC,
                  timing.duration > .zero, timing.start >= .zero, timing.start <= VideoAudioTiming.startup,
                  abs((timing.end - duration).seconds) <= VideoAudioTiming.packet.seconds
            else { throw VideoCaptureError.invalid }
        }
        try Task.checkCancellation()
        return VideoDraft(files: files, url: url, quality: quality, hasAudio: audio,
                          durationMS: Int((length.seconds * 1000).rounded()),
                          picture: VideoFraming.picture(stored: stored, transform: orientation))
    }

    /// The clear file stays until its sealed copy is queued. Muting writes one more clear copy.
    /// Recording stops with 50 MB to spare, so a clip cut short by a full phone still passes unmuted.
    func requireSpaceToSeal(muted: Bool) throws {
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try files.requireSpace(bytes + 10_000_000)
        guard muted, hasAudio else { return }
        do { try files.requireSpace(2 * bytes + 10_000_000) }
        catch CocoaError.fileWriteOutOfSpace { throw VideoCaptureError.insufficientSpaceToMute }
    }

    func mutedCopy() async throws -> VideoDraft {
        try Task.checkCancellation()
        guard hasAudio else { return self }
        let source = AVURLAsset(url: url)
        guard let track = try await source.loadTracks(withMediaType: .video).first else {
            throw VideoCaptureError.invalid
        }
        let (range, transform) = try await track.load(.timeRange, .preferredTransform)
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoCaptureError.invalid }
        try video.insertTimeRange(range, of: track, at: .zero)
        video.preferredTransform = transform
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw VideoCaptureError.invalid }
        export.metadata = []
        export.directoryForTemporaryFiles = files.scratch
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try Self.checkBounds(bytes: bytes, duration: range.duration, quality: quality)
        let target: URL
        do { target = try files.newRecording(reserving: bytes) }
        catch CocoaError.fileWriteOutOfSpace { throw VideoCaptureError.insufficientSpace }
        do {
            try await export.export(to: target, as: .mp4)
            return try await Self.validated(files: files, url: target, quality: quality, audio: false,
                                            duration: range.duration, transform: transform)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }
}
