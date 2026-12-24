@preconcurrency import AVFoundation
import CoreImage
import Photos

/// Where saved copies go. Tests use their own, never the real library.
protocol PhotoLibrary: Sendable {
    /// Asks the first time.
    func authorize() async -> Bool
    func addPhoto(_ jpeg: Data) async throws
    func addVideo(_ file: URL) async throws
}

/// May only add. Mirage never reads the library.
struct SystemPhotoLibrary: PhotoLibrary {
    func authorize() async -> Bool {
        [.authorized, .limited].contains(await PHPhotoLibrary.requestAuthorization(for: .addOnly))
    }

    func addPhoto(_ jpeg: Data) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: jpeg, options: nil)
        }
    }

    func addVideo(_ file: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: nil)
        }
    }
}

/// Runs `prepare` when the copy is ready, just before Photos gets it. A failure there ends the save.
/// Otherwise `finish` follows once with what Photos did.
struct SaveRecord: Sendable {
    let prepare: @Sendable () async throws -> UUID?
    let finish: @Sendable (UUID, Bool) async -> Void
}

/// Makes the copy for one save and gives it to Photos. Clear video exists only in scratch storage,
/// and only until the save ends in any way. A launch removes what a crash leaves there.
actor CameraRoll {
    enum Failure: Error { case notAllowed, unreadable }
    typealias Progress = @Sendable (Double) -> Void
    private static let spare = 10_000_000

    private let library: PhotoLibrary
    private let files: VideoFiles
    private let allowed: @Sendable () -> Bool
    private let record: SaveRecord?
    private var reported = 0.0
    // Reading frames blocks, so it gets its own thread.
    private let queue = DispatchSerialQueue(label: "camera roll", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(library: PhotoLibrary, files: VideoFiles, allowed: @escaping @Sendable () -> Bool = { true },
         record: SaveRecord? = nil) {
        self.library = library
        self.files = files
        self.allowed = allowed
        self.record = record
    }

    func save(photo: SealedPhoto, marks: SnapMarks) async throws {
        try check()
        try files.requireSpace(PhotoCodec.maximumJPEGBytes + Self.spare)
        let jpeg = try PhotoCodec.copy(marks.isEmpty ? photo : PhotoCodec.adding(marks, to: photo))
        try await add { try await library.addPhoto(jpeg) }
    }

    func save(draft: VideoDraft, muted: Bool, marks: SnapMarks,
              progress: @escaping Progress = { _ in }) async throws {
        try check()
        reported = 0
        try await save(draft.url, muted: muted, marks: marks, progress: progress)
    }

    /// Each framework reports a full disk in its own way, some inside a general error.
    static func isOutOfSpace(_ error: any Error) -> Bool {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, CocoaError.fileWriteOutOfSpace.rawValue),
             (AVFoundationErrorDomain, AVError.diskFull.rawValue),
             (PHPhotosErrorDomain, PHPhotosError.notEnoughSpace.rawValue),
             (NSPOSIXErrorDomain, Int(ENOSPC)),
             (NSOSStatusErrorDomain, -34): return true // dskFulErr
        default: return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isOutOfSpace) ?? false
        }
    }

    /// The size of a video once its picture is encoded again.
    private static func encodedBytes(_ quality: VideoQuality, seconds: Double) -> Int {
        Int(seconds * Double(quality.bitRate + VideoQuality.audioBitRate) / 8)
    }

    func save(video: SealedVideo, metadata: VideoMetadata? = nil, marks: SnapMarks,
              progress: @escaping Progress = { _ in }) async throws {
        try check()
        reported = 0
        let size = try Int64(video.manifest.validate())
        var copy = Int(size)
        if !marks.isEmpty, let metadata {
            copy = max(copy, Self.encodedBytes(metadata.quality, seconds: Double(metadata.durationMS) / 1_000))
        }
        // The clear video, the copy and what Photos keeps.
        let clear = try files.newRecording(reserving: Int(size) + 2 * copy + Self.spare)
        defer { Self.remove(clear) }
        try await withTaskCancellationHandler {
            try ProtectedFiles.write(Data(), to: clear)
            let file = try FileHandle(forWritingTo: clear)
            defer { try? file.close() }
            for start in stride(from: 0, to: size, by: VideoManifest.clearPartSize) {
                try check()
                let end = min(size, start + Int64(VideoManifest.clearPartSize))
                try autoreleasepool {
                    try file.write(contentsOf: VideoParts.read(start..<end, from: video, in: files.committed))
                }
                report(0.1 * Double(end) / Double(size), to: progress)
            }
        } onCancel: { Self.remove(clear) }
        try await save(clear, muted: false, marks: marks, progress: progress)
    }

    private func save(_ source: URL, muted: Bool, marks: SnapMarks, progress: @escaping Progress) async throws {
        let export = try await Export(source, muted: muted, marks: marks)
        let copy = try files.newRecording(reserving: 2 * export.bytes + Self.spare)
        defer { Self.remove(copy) }
        try await withTaskCancellationHandler {
            try await write(export, to: copy, progress: progress)
        } onCancel: { Self.remove(copy) }
        report(1, to: progress)
        try await add { try await library.addVideo(copy) }
    }

    /// Once the notice is stored nothing stops this, so that it always says what Photos did.
    private func add(_ copy: () async throws -> Void) async throws {
        try check()
        let notice = try await record?.prepare()
        do {
            try await copy()
        } catch {
            if let notice { await record?.finish(notice, false) }
            throw error
        }
        if let notice { await record?.finish(notice, true) }
    }

    private func check() throws {
        try Task.checkCancellation()
        guard allowed() else { throw Failure.notAllowed }
    }

    private func report(_ value: Double, to progress: Progress) {
        guard value == 1 || value >= reported + 0.01 else { return }
        reported = value
        progress(value)
    }

    private static func remove(_ file: URL) { try? FileManager.default.removeItem(at: file) }

    /// Copies the encoded picture and sound as they are. Only a picture that gets text is encoded again.
    private func write(_ export: Export, to file: URL, progress: Progress) async throws {
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        writer.directoryForTemporaryFiles = files.scratch
        writer.metadata = []
        let reader = export.reader
        defer {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
        }
        for track in export.tracks {
            guard reader.canAdd(track.output), writer.canAdd(track.input) else { throw Failure.unreadable }
            track.output.alwaysCopiesSampleData = false
            track.input.metadata = []
            reader.add(track.output)
            writer.add(track.input)
        }
        guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
        guard writer.startWriting() else { throw writer.error ?? Failure.unreadable }
        try ProtectedFiles.protect(file)
        writer.startSession(atSourceTime: .zero)
        let start = reported
        var tracks = export.tracks
        while !tracks.isEmpty {
            try check()
            guard writer.status == .writing else { throw writer.error ?? Failure.unreadable }
            // The writer wants picture and sound in turns, and decides whose turn it is.
            guard let index = tracks.firstIndex(where: { $0.input.isReadyForMoreMediaData }) else {
                try await Task.sleep(for: .milliseconds(5))
                continue
            }
            let track = tracks[index]
            // The writer stays outside, because it is still in use after this.
            let taken = autoreleasepool {
                guard let sample = track.output.copyNextSampleBuffer() else {
                    track.input.markAsFinished()
                    tracks.remove(at: index)
                    return true
                }
                guard track.input.append(sample) else { return false }
                if track.input.mediaType == .video, sample.presentationTimeStamp.isNumeric {
                    let done = sample.presentationTimeStamp.seconds / export.duration.seconds
                    report(min(0.99, start + (1 - start) * done), to: progress)
                }
                return true
            }
            guard taken else { throw writer.error ?? Failure.unreadable }
        }
        guard reader.status == .completed else { throw reader.error ?? Failure.unreadable }
        writer.endSession(atSourceTime: export.duration)
        await writer.finishWriting()
        try check()
        guard writer.status == .completed else { throw writer.error ?? Failure.unreadable }
    }

    /// What to read, and how to write it.
    private struct Export {
        struct Track {
            let output: AVAssetReaderOutput
            let input: AVAssetWriterInput
        }
        let reader: AVAssetReader
        let duration: CMTime
        let bytes: Int
        private(set) var tracks: [Track] = []

        init(_ file: URL, muted: Bool, marks: SnapMarks) async throws {
            let asset = AVURLAsset(url: file, options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: true,
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
                AVURLAssetOverrideMIMETypeKey: "video/mp4"
            ])
            let (duration, all) = try await asset.load(.duration, .tracks)
            guard duration.isNumeric, duration > .zero, let video = all.first(where: { $0.mediaType == .video })
            else { throw Failure.unreadable }
            self.duration = duration
            reader = try AVAssetReader(asset: asset)
            var bytes = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
            if !marks.isEmpty {
                let quality = try await Self.quality(of: video)
                bytes = max(bytes, CameraRoll.encodedBytes(quality, seconds: duration.seconds))
                tracks.append(try await Self.drawing(marks, on: video, of: asset, quality: quality))
            } else {
                tracks.append(try await Self.copying(video))
            }
            self.bytes = bytes
            if !muted, let sound = all.first(where: { $0.mediaType == .audio }) { tracks.append(try await Self.copying(sound)) }
        }

        private static func copying(_ track: AVAssetTrack) async throws -> Track {
            let (formats, transform, scale) = try await track.load(.formatDescriptions, .preferredTransform, .naturalTimeScale)
            guard let format = formats.first else { throw Failure.unreadable }
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
            if track.mediaType == .video {
                input.transform = transform
                input.mediaTimeScale = scale
            }
            return Track(output: AVAssetReaderTrackOutput(track: track, outputSettings: nil), input: input)
        }

        private static func quality(of video: AVAssetTrack) async throws -> VideoQuality {
            let (size, rate, formats) = try await video.load(.naturalSize, .nominalFrameRate, .formatDescriptions)
            // Every clip that can have text or a drawing is in these colors.
            guard let format = formats.first,
                  CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                    as? String == AVVideoTransferFunction_ITU_R_709_2,
                  let quality = VideoQuality.allCases.first(where: {
                      size == CGSize(width: $0.width, height: $0.height) && abs(rate - Float($0.fps)) < 1
                  }) else { throw Failure.unreadable }
            return quality
        }

        private static func drawing(_ marks: SnapMarks, on video: AVAssetTrack, of asset: AVAsset,
                                    quality: VideoQuality) async throws -> Track {
            let (stored, transform, scale) = try await video.load(.naturalSize, .preferredTransform, .naturalTimeScale)
            let picture = VideoFraming.picture(stored: stored, transform: transform)
            let added = try image(of: marks, on: picture)
            // The screen mixes colors as they are stored, without going through linear light.
            let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
            let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
                request.finish(with: added.composited(over: request.sourceImage), context: context)
            }
            composition.renderSize = picture
            composition.sourceTrackIDForFrameTiming = video.trackID
            composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ])
            output.videoComposition = composition
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: quality.encoding(width: Int(picture.width),
                                                                                               height: Int(picture.height)))
            input.mediaTimeScale = scale
            return Track(output: output, input: input)
        }

        /// Only the part of the picture that they cover, at its place. Core Image counts from the bottom.
        private static func image(of marks: SnapMarks, on picture: CGSize) throws -> CIImage {
            let area = marks.area(on: picture).integral
            // Everything was drawn beside the picture.
            guard !area.isEmpty else { return .empty() }
            guard let space = CGColorSpace(name: CGColorSpace.itur_709),
                  let context = CGContext(data: nil, width: Int(area.width), height: Int(area.height), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw Failure.unreadable }
            context.translateBy(x: -area.minX, y: area.maxY)
            context.scaleBy(x: 1, y: -1)
            marks.draw(in: context, picture: picture)
            guard let image = context.makeImage() else { throw Failure.unreadable }
            return CIImage(cgImage: image).transformed(by: .init(translationX: area.minX, y: picture.height - area.maxY))
        }
    }
}
