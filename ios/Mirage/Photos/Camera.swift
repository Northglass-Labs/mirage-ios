@preconcurrency import AVFoundation
import SwiftUI

struct Draft {
    let photo: SealedPhoto
    let image: CGImage

    nonisolated static func prepare(_ bytes: Data, framing: CGSize) async throws -> Draft {
        let photo = try PhotoCodec.prepare(bytes, framing: framing)
        return try Draft(photo: photo, image: PhotoCodec.render(photo))
    }
}

@MainActor @Observable
final class Camera {
    enum State { case starting, ready, denied, unavailable }
    private let device = CaptureDevice()
    private(set) var generation = UUID()
    private(set) var state = State.starting
    private(set) var front = false
    var reviewSize: CGSize = .zero
    fileprivate let surface = CameraSurface.Surface()
    @ObservationIgnored private var vault: Vault?
    @ObservationIgnored private var interruptions: [NSObjectProtocol] = []
    @ObservationIgnored private var finishing: Task<VideoDraft, Error>?
    @ObservationIgnored private var videoID: UUID?
    @ObservationIgnored var onVideoLimit: (@MainActor () -> Void)?
    @ObservationIgnored var onVideoInterruption: (@MainActor (VideoCaptureError) -> Void)?

    init() {
        // Setting the preview session reconfigures AVFoundation. Do this once,
        // before start() can run, even if SwiftUI later replaces the host view.
        surface.preview.videoGravity = .resizeAspectFill
        surface.preview.session = device.session
    }

    #if DEBUG
    var synthetic: SyntheticScenario?
    @ObservationIgnored private var generatedVideo: Task<VideoDraft, Error>?
    #endif

    func start() async {
        cancelVideo()
        let request = UUID()
        generation = request
        state = .starting
        #if DEBUG
        if let synthetic {
            state = synthetic == .denied ? .denied : .ready
            return
        }
        #endif
        let authorized = await AVCaptureDevice.requestAccess(for: .video)
        guard request == generation, !Task.isCancelled else { return }
        guard authorized else { state = .denied; return }
        let ready = await device.start(front: front) { [weak self] in
            self?.photoUnavailable(for: request)
        }
        guard request == generation else { return }
        state = ready ? .ready : .unavailable
    }

    func flip() async {
        guard videoID == nil else { return }
        front.toggle()
        await start()
    }

    func stop() {
        // stop() on the capture queue also discards any clip. Avoid restarting
        // a stopped session as part of recovery while leaving the camera.
        finishing?.cancel()
        clearVideo()
        generation = UUID()
        state = .starting
        device.stop()
    }

    func photoUnavailable(for request: UUID) {
        guard generation == request else { return }
        state = .unavailable
    }

    func capture() async throws -> Data {
        guard state == .ready, videoID == nil else { throw PhotoCodec.Failure.invalidImage }
        #if DEBUG
        if synthetic != nil { return try SyntheticScenario.jpeg() }
        #endif
        let request = generation
        let bytes = try await device.capture()
        guard request == generation else { throw CancellationError() }
        return bytes
    }

    func useVideoStorage(in vault: Vault) {
        cancelVideo()
        self.vault = vault
    }

    var microphone: AVAuthorizationStatus {
        #if DEBUG
        if let synthetic { return synthetic == .videoDenied ? .denied : .authorized }
        #endif
        return AVCaptureDevice.authorizationStatus(for: .audio)
    }

    private var authorized: Bool {
        #if DEBUG
        if let synthetic { return synthetic != .denied }
        #endif
        return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    func requestMicrophone() async -> Bool {
        guard state == .ready else { return false }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    func supportedVideoQualities() async -> Set<VideoQuality> {
        guard state == .ready, videoID == nil else { return [] }
        #if DEBUG
        if let synthetic {
            switch synthetic {
            case .videoPhotoOnly: return front ? [.hd60] : []
            case .videoLimit: return [.hd60]
            case .videoLens where front: return [.hd60]
            default: return Set(VideoQuality.allCases)
            }
        }
        #endif
        let request = generation
        let available = await device.supportedVideoQualities()
        return generation == request && !Task.isCancelled ? available : []
    }

    func beginVideo(quality: VideoQuality, audio: Bool) async throws {
        try Task.checkCancellation()
        guard state == .ready, videoID == nil, let vault, authorized
        else { throw VideoCaptureError.interrupted }
        guard !audio || microphone == .authorized else { throw VideoCaptureError.microphone }
        let id = UUID()
        videoID = id
        observeInterruptions(id: id, audio: audio)
        do {
            let event: @MainActor @Sendable (VideoCaptureError?) -> Void = { [weak self] failure in
                guard let self, self.videoID == id else { return }
                if let failure {
                    self.interrupt(id, failure)
                } else if self.finishing == nil {
                    if let onVideoLimit = self.onVideoLimit { onVideoLimit() }
                    else { self.cancelVideo() }
                }
            }
            #if DEBUG
            if let synthetic {
                if synthetic == .videoMicrophoneFailure, audio {
                    self.synthetic = .capture
                    throw VideoCaptureError.microphone
                }
                let untilLimit = synthetic == .videoLimit
                generatedVideo = Task {
                    do {
                        let draft = try await SyntheticScenario.movie(vault.videoFiles, quality: quality,
                                                                      audio: audio, untilLimit: untilLimit)
                        if untilLimit { event(nil) }
                        return draft
                    } catch {
                        event(error as? VideoCaptureError ?? .invalid)
                        throw error
                    }
                }
                return
            }
            #endif
            try await device.beginVideo(id: id, vault: vault, quality: quality, audio: audio, event: event)
            guard id == videoID, !Task.isCancelled else { throw CancellationError() }
        } catch {
            if id == videoID { cancelVideo() }
            else { device.cancelVideo(id: id) }
            throw error
        }
    }

    func endVideo() async throws -> VideoDraft {
        guard let id = videoID, finishing == nil else { throw CancellationError() }
        defer { if videoID == id { clearVideo() } }
        let task: Task<VideoDraft, Error>
        #if DEBUG
        if let generatedVideo { task = generatedVideo }
        else { task = Task { [device] in try await device.endVideo(id: id) } }
        #else
        task = Task { [device] in try await device.endVideo(id: id) }
        #endif
        finishing = task
        let draft = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        guard id == videoID, !Task.isCancelled else {
            draft.discard()
            throw CancellationError()
        }
        guard authorized, !draft.hasAudio || microphone == .authorized else {
            draft.discard()
            throw VideoCaptureError.interrupted
        }
        return draft
    }

    func cancelVideo() {
        guard let id = videoID else { return }
        finishing?.cancel()
        clearVideo()
        device.cancelVideo(id: id)
    }

    private func clearVideo() {
        #if DEBUG
        generatedVideo?.cancel()
        generatedVideo = nil
        #endif
        videoID = nil
        finishing = nil
        for observer in interruptions { NotificationCenter.default.removeObserver(observer) }
        interruptions.removeAll()
    }

    private func interrupt(_ id: UUID, _ failure: VideoCaptureError) {
        guard videoID == id else { return }
        cancelVideo()
        onVideoInterruption?(failure)
    }

    private func observeInterruptions(id: UUID, audio: Bool) {
        func watch(_ name: Notification.Name, object: AnyObject? = nil) {
            let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) {
                [weak self] _ in Task { @MainActor in self?.interrupt(id, .interrupted) }
            }
            interruptions.append(token)
        }
        watch(UIApplication.didEnterBackgroundNotification)
        if audio { watch(AVAudioSession.interruptionNotification) }
        #if DEBUG
        // The simulator's disconnected hardware session can report an error
        // asynchronously after preview setup. It isn't the generated source.
        if synthetic != nil { return }
        #endif
        watch(AVCaptureSession.wasInterruptedNotification, object: device.session)
        watch(AVCaptureSession.runtimeErrorNotification, object: device.session)
    }
}

struct PhotoSessionStatus {
    let running: Bool
    let interrupted: Bool
    let jpegConnected: Bool

    func recover(restart: () -> Self) -> Camera.State {
        let result = !running && !interrupted ? restart() : self
        return result.running && !result.interrupted && result.jpegConnected ? .ready : .unavailable
    }
}

// After initial preview attachment, all session mutations run on queue.
private final class CaptureDevice: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "mirage.camera")
    private let output = AVCapturePhotoOutput()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var pending: [Int64: CheckedContinuation<Data, Error>] = [:]
    private var recording: Recording?
    private var unavailable: (@MainActor @Sendable () -> Void)?

    func start(front: Bool, unavailable: @escaping @MainActor @Sendable () -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.unavailable = nil
                discardRecording()
                if session.isRunning { session.stopRunning() }
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video,
                                                           position: front ? .front : .back),
                      let input = try? AVCaptureDeviceInput(device: device) else {
                    return continuation.resume(returning: false)
                }
                session.beginConfiguration()
                session.sessionPreset = .photo
                for old in session.inputs { session.removeInput(old) }
                if session.canAddInput(input) { session.addInput(input) }
                if session.outputs.isEmpty, session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
                guard !session.inputs.isEmpty, let connection = output.connection(with: .video) else {
                    return continuation.resume(returning: false)
                }
                rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = front
                }
                self.unavailable = unavailable
                continuation.resume(returning: checkPhotoSession())
            }
        }
    }

    func stop() {
        queue.async { [self] in
            unavailable = nil
            discardRecording()
            for item in pending.values { item.resume(throwing: CancellationError()) }
            pending.removeAll()
            rotation = nil
            if session.isRunning { session.stopRunning() }
        }
    }

    private var photoStatus: PhotoSessionStatus {
        let connection = output.connection(with: .video)
        return PhotoSessionStatus(running: session.isRunning, interrupted: session.isInterrupted,
                                  jpegConnected: connection?.isEnabled == true && connection?.isActive == true &&
                                    output.availablePhotoCodecTypes.contains(.jpeg))
    }

    // startRunning is synchronous. Recheck the actual connection after it
    // returns, including after a runtime error during writer finalization.
    @discardableResult
    private func checkPhotoSession() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let unavailable else { return false }
        let result = photoStatus.recover {
            session.startRunning()
            return photoStatus
        }
        guard result == .ready else {
            self.unavailable = nil
            Task { @MainActor in unavailable() }
            return false
        }
        return true
    }

    func capture() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard recording == nil, checkPhotoSession() else {
                    return continuation.resume(throwing: PhotoCodec.Failure.invalidImage)
                }
                if let angle = rotation?.videoRotationAngleForHorizonLevelCapture,
                   let connection = output.connection(with: .video),
                   connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                pending[settings.uniqueID] = continuation
                output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let bytes = error == nil ? photo.fileDataRepresentation() : nil
        queue.async { [self] in
            guard let item = pending.removeValue(forKey: id) else { return }
            if let bytes { item.resume(returning: bytes) }
            else { item.resume(throwing: PhotoCodec.Failure.invalidImage) }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = settings.uniqueID
        queue.async { [self] in
            pending.removeValue(forKey: id)?.resume(throwing: PhotoCodec.Failure.invalidImage)
        }
    }
}

// Each press gets fresh outputs. A frame already enqueued by a previous
// connection can therefore never reach the next writer.
private final class Recording {
    let id: UUID
    let video = AVCaptureVideoDataOutput()
    let sound: AVCaptureAudioDataOutput?
    let microphone: AVCaptureDeviceInput?
    let recorder: VideoRecorder
    let event: @MainActor @Sendable (VideoCaptureError?) -> Void
    var stopped = false

    init(id: UUID, audio: Bool, recorder: VideoRecorder,
         event: @escaping @MainActor @Sendable (VideoCaptureError?) -> Void) throws {
        self.id = id
        self.recorder = recorder
        self.event = event
        if audio {
            guard let device = AVCaptureDevice.default(for: .audio) else { throw VideoCaptureError.microphone }
            microphone = try AVCaptureDeviceInput(device: device)
            sound = AVCaptureAudioDataOutput()
        } else {
            microphone = nil
            sound = nil
        }
    }
}

extension CaptureDevice: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var lens: AVCaptureDevice? {
        session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device }.first { $0.hasMediaType(.video) }
    }

    func supportedVideoQualities() async -> Set<VideoQuality> {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard session.isRunning, recording == nil, let lens else { return continuation.resume(returning: []) }
                continuation.resume(returning: Set(VideoQuality.allCases.filter { $0.format(on: lens) != nil }))
            }
        }
    }

    func beginVideo(id: UUID, vault: Vault, quality: VideoQuality, audio: Bool,
                    event: @escaping @MainActor @Sendable (VideoCaptureError?) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    guard recording == nil, pending.isEmpty, checkPhotoSession(),
                          let lens, let format = quality.format(on: lens), let rotation
                    else { throw VideoCaptureError.unsupported }
                    let writer = try VideoRecorder(files: vault.videoFiles, quality: quality, audio: audio,
                                                   angle: rotation.videoRotationAngleForHorizonLevelCapture,
                                                   front: lens.position == .front)
                    let clip = try Recording(id: id, audio: audio, recorder: writer, event: event)
                    recording = clip
                    try configure(clip, lens: lens, format: format, quality: quality)
                    guard session.isRunning, !session.isInterrupted, lens.activeFormat == format,
                          lens.activeVideoMinFrameDuration == quality.frameInterval,
                          lens.activeVideoMaxFrameDuration == quality.frameInterval
                    else { throw VideoCaptureError.unsupported }
                    // A missing camera stream must also stop. Reject a partial
                    // minute if a hardware fault prevented the final frames.
                    queue.asyncAfter(deadline: .now() + .seconds(VideoCaptureLimit.seconds)) { [weak self] in
                        guard let self, let clip = self.recording, clip.id == id, !clip.stopped else { return }
                        self.stopRecording(clip.recorder.limit.deadlineError(at: .now))
                    }
                    continuation.resume()
                } catch {
                    if recording?.id == id {
                        discardRecording()
                        checkPhotoSession()
                    }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func configure(_ clip: Recording, lens: AVCaptureDevice, format: AVCaptureDevice.Format,
                           quality: VideoQuality) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.removeOutput(output)
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        try lens.lockForConfiguration()
        lens.activeFormat = format
        lens.activeColorSpace = .sRGB
        lens.automaticallyAdjustsVideoHDREnabled = false
        lens.isVideoHDREnabled = false
        lens.activeVideoMinFrameDuration = quality.frameInterval
        lens.activeVideoMaxFrameDuration = quality.frameInterval
        lens.unlockForConfiguration()

        let video = clip.video
        video.alwaysDiscardsLateVideoFrames = true
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = false
        guard session.canAddOutput(video) else { throw VideoCaptureError.unsupported }
        session.addOutput(video)
        guard let connection = video.connection(with: .video),
              connection.isVideoRotationAngleSupported(0) else { throw VideoCaptureError.unsupported }
        connection.videoRotationAngle = 0
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        guard let pixelType = video.availableVideoPixelFormatTypes.first(where: {
            $0 == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || $0 == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }) else { throw VideoCaptureError.unsupported }
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelType]
        video.setSampleBufferDelegate(self, queue: queue)
        if let microphone = clip.microphone, let sound = clip.sound {
            guard session.canAddInput(microphone) else { throw VideoCaptureError.microphone }
            session.addInput(microphone)
            guard session.canAddOutput(sound) else { throw VideoCaptureError.microphone }
            session.addOutput(sound)
            sound.setSampleBufferDelegate(self, queue: queue)
        }
    }

    private func restorePhoto(_ clip: Recording) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !clip.stopped else { return }
        clip.stopped = true
        clip.video.setSampleBufferDelegate(nil, queue: nil)
        clip.sound?.setSampleBufferDelegate(nil, queue: nil)
        session.beginConfiguration()
        for item in session.outputs where item === clip.video || item === clip.sound { session.removeOutput(item) }
        if let microphone = clip.microphone, session.inputs.contains(microphone) { session.removeInput(microphone) }
        session.automaticallyConfiguresCaptureDeviceForWideColor = true
        session.sessionPreset = .photo
        if let lens, (try? lens.lockForConfiguration()) != nil {
            lens.automaticallyAdjustsVideoHDREnabled = true
            lens.unlockForConfiguration()
        }
        if session.canAddOutput(output) { session.addOutput(output) }
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = lens?.position == .front
        }
        session.commitConfiguration()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let clip = recording, !clip.stopped else { return }
        do {
            if output === clip.video {
                if try clip.recorder.appendVideo(sampleBuffer) { stopRecording(nil) }
            } else if output === clip.sound {
                try clip.recorder.appendAudio(sampleBuffer)
            }
        } catch {
            stopRecording(error as? VideoCaptureError ?? .invalid)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let clip = recording, output === clip.video, clip.recorder.hasStarted else { return }
        stopRecording(.interrupted)
    }

    private func stopRecording(_ failure: VideoCaptureError?) {
        guard let clip = recording, !clip.stopped else { return }
        restorePhoto(clip)
        let result = checkPhotoSession() ? failure : VideoCaptureError.interrupted
        if result != nil { discardRecording() }
        Task { @MainActor [event = clip.event] in event(result) }
    }

    private func discardRecording() {
        guard let clip = recording else { return }
        restorePhoto(clip)
        recording = nil
        clip.recorder.cancel()
    }

    func cancelVideo(id: UUID) {
        queue.async { [self] in
            if recording?.id == id { discardRecording() }
            if recording == nil { checkPhotoSession() }
        }
    }

    func endVideo(id: UUID) async throws -> VideoDraft {
        let recorder: VideoRecorder = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let clip = recording, clip.id == id else { return continuation.resume(throwing: CancellationError()) }
                guard clip.stopped || clip.recorder.limit.recent(at: .now) else {
                    discardRecording()
                    checkPhotoSession()
                    return continuation.resume(throwing: VideoCaptureError.interrupted)
                }
                restorePhoto(clip)
                guard checkPhotoSession() else {
                    discardRecording()
                    return continuation.resume(throwing: VideoCaptureError.interrupted)
                }
                recording = nil
                continuation.resume(returning: clip.recorder)
            }
        }
        return try await recorder.finish()
    }
}

struct CameraSurface: UIViewRepresentable {
    let camera: Camera
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> UIView {
        // Each representable owns a new container. Only the live camera moves
        // the preview, so teardown of a departing host cannot disconnect it.
        let host = UIView()
        let surface = camera.surface
        surface.frame = host.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(surface)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {}
}
