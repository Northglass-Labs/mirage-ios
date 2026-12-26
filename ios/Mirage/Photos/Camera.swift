@preconcurrency import AVFoundation
import SwiftUI
import Synchronization

struct Draft {
    let photo: SealedPhoto
    let image: CGImage

    nonisolated static func prepare(_ bytes: Data, framing: CGSize) async throws -> Draft {
        let photo = try PhotoCodec.prepare(bytes, framing: framing)
        return try Draft(photo: photo, image: PhotoCodec.render(photo))
    }
}

enum RecordingZoom {
    // Ignore a small amount of thumb movement. A constant finger speed
    // then produces an approximately constant *relative* change in scale.
    private static let slack: CGFloat = 8
    /// How far up reaches the closest zoom.
    static let travel: CGFloat = 268

    static func factor(travel: CGFloat, maximum: CGFloat) -> CGFloat {
        let fraction = min(1, max(0, (travel - slack) / (Self.travel - slack)))
        let limit = max(1, min(maximum, 6))
        return min(limit, pow(limit, fraction))
    }
}

/// The lenses of a camera, as the zoom that people know them by. The wide lens is 1×.
struct LensZoom: Equatable, Sendable {
    static let single = LensZoom(multiplier: 1, factors: [])

    /// Turns the device's own factor, which starts at 1 for its widest lens, into the one to show.
    let multiplier: CGFloat
    /// Empty if there is nothing to choose.
    let factors: [CGFloat]

    private init(multiplier: CGFloat, factors: [CGFloat]) {
        self.multiplier = multiplier
        self.factors = factors
    }

    /// `native` are the factors at which the middle of a sensor is as sharp as a lens of its own.
    init(multiplier: CGFloat, switchOvers: [CGFloat], native: [CGFloat], maximum: CGFloat) {
        func shown(_ factor: CGFloat) -> CGFloat { (factor * multiplier * 10).rounded() / 10 }
        let double = native.map(shown).filter { $0 == 2 }
        let factors = Set(([1] + switchOvers).filter { $0 <= maximum }.map(shown) + double).sorted()
        self.multiplier = multiplier
        self.factors = factors.count > 1 ? factors : []
    }

    /// How far a pinch goes. Beyond three times the longest lens a photo is only a blur.
    func range(minimum: CGFloat, maximum: CGFloat) -> ClosedRange<CGFloat> {
        let low = minimum * multiplier, high = maximum * multiplier
        return low...max(low, min(high, max(6, 3 * (factors.last ?? 1))))
    }

    static func text(_ factor: CGFloat) -> String {
        Double(factor).formatted(.number.precision(.fractionLength(0...1))) + "×"
    }
}

/// The writing of a clip. Whoever ended the recording can cancel it, until someone else keeps the clip.
private final class ClipEnding: Sendable {
    private let task: Task<VideoDraft, Error>
    private let kept = Mutex(false)
    var isKept: Bool { kept.withLock { $0 } }

    init(_ task: Task<VideoDraft, Error>) { self.task = task }

    var draft: VideoDraft { get async throws { try await task.value } }

    func cancel() { if !isKept { task.cancel() } }

    func keep() -> Task<VideoDraft, Error> {
        kept.withLock { $0 = true }
        return task
    }
}

@MainActor @Observable
final class Camera {
    enum State { case starting, ready, denied, unavailable }
    private let device = CaptureDevice()
    private(set) var generation = UUID()
    /// Changes even if what stopped the camera is over at once, so that the camera screen starts it again.
    private(set) var stops = 0
    private(set) var state = State.starting
    private(set) var front = false
    private(set) var flashAvailable = false
    private(set) var flashEnabled = false
    private(set) var zoom: CGFloat = 1
    /// To choose from, such as 0.5×, 1× and 4×. Empty for a camera with one lens.
    private(set) var lenses: [CGFloat] = []
    /// The chosen one. A slide zooms in from here. It stays until the camera is flipped.
    private(set) var lens: CGFloat = 1
    /// Set while a pinch has moved away from the lens, before a photo or recording.
    private(set) var pinched: CGFloat?
    /// Where a slide zooms in from, and what a recording goes back to.
    var base: CGFloat { pinched ?? lens }
    @ObservationIgnored private var pinchRange: ClosedRange<CGFloat> = 1...1
    @ObservationIgnored private var maximumZoom: CGFloat = 1
    fileprivate let surface = CameraSurface.Surface()
    @ObservationIgnored private var vault: Vault?
    @ObservationIgnored private var interruptions: [NSObjectProtocol] = []
    /// These watch the picture while nothing is recorded.
    @ObservationIgnored private var idleInterruptions: [NSObjectProtocol] = []
    /// The system gave the camera back since the latest start began, which may have asked for it too early.
    @ObservationIgnored private var givenBack = false
    @ObservationIgnored private var finishing: ClipEnding?
    // The clip of a recording that the user did not end.
    @ObservationIgnored private var kept: (id: UUID, interruptions: [NSObjectProtocol], lost: @MainActor () -> Void)?
    @ObservationIgnored lazy var calls = CallMonitor()
    @ObservationIgnored lazy var callInProgress: @MainActor () -> Bool = { [calls] in calls.inProgress }
    // A long recording must not let the phone lock. Every way out clears this.
    @ObservationIgnored private var videoID: UUID? {
        didSet { UIApplication.shared.isIdleTimerDisabled = videoID != nil }
    }
    @ObservationIgnored private var began = false
    @ObservationIgnored private var filmed = false
    /// There is a clip to keep. The first frame can be written before `beginVideo` returns.
    var recorded: Bool { began && filmed }
    // What happened since the latest recording began. A call can be announced before or after it
    // takes the microphone.
    @ObservationIgnored private var called = false
    @ObservationIgnored private var microphoneTaken = false
    /// A call began during the latest recording and goes on. It may not have taken anything yet.
    var callGoesOn: Bool { called && callInProgress() }
    @ObservationIgnored var onVideoLimit: (@MainActor () -> Void)?
    /// Siri, an alarm or a call that is not known yet took the microphone, or no more sound arrives.
    @ObservationIgnored var onMicrophoneTaken: (@MainActor () -> Void)?
    @ObservationIgnored var onVideoStatus: (@MainActor (RecordingStatus) -> Void)?
    @ObservationIgnored var onVideoInterruption: (@MainActor (VideoCaptureError) -> Void)?

    init() {
        // Setting the preview session reconfigures AVFoundation. Do this once,
        // before start() can run, even if SwiftUI later replaces the host view.
        surface.preview.videoGravity = .resizeAspectFill
        surface.preview.session = device.session
    }

    #if DEBUG
    var synthetic: SyntheticScenario?
    /// Whether the generated lens is ready, once it has started as a real one does. Otherwise it is at once.
    @ObservationIgnored var simulatedStart: (@MainActor () async -> Bool)?
    var captureSession: AVCaptureSession { device.session }
    var isFinishingVideo: Bool { finishing != nil }
    var releaseTime: CMTime? { (videoID ?? kept?.id).flatMap(device.release.time) }
    @ObservationIgnored private let simulatedPreview = UIImageView()
    @ObservationIgnored private var generatedVideo: Task<VideoDraft, Error>?

    // Feed the same source through the full-size preview and the photo encoder.
    private func simulateLens() throws {
        let bytes = try SyntheticScenario.jpeg()
        guard let image = UIImage(data: bytes) else { throw PhotoCodec.Failure.invalidImage }
        simulatedPreview.image = front ? image.withHorizontallyFlippedOrientation() : image
        simulatedPreview.contentMode = .scaleAspectFill
        simulatedPreview.clipsToBounds = true
        simulatedPreview.frame = surface.bounds
        simulatedPreview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.addSubview(simulatedPreview)
    }
    #endif

    func start() async {
        cancelVideo()
        flashAvailable = false
        flashEnabled = false
        let request = UUID()
        generation = request
        state = .starting
        givenBack = false
        observeIdleInterruptions(for: request)
        #if DEBUG
        if let synthetic {
            if synthetic == .denied { state = .denied; return }
            var ready = true
            if let simulatedStart {
                ready = await simulatedStart()
                guard request == generation else { return }
            }
            if ready, (try? simulateLens()) == nil { ready = false }
            started(ready)
            flashAvailable = state == .ready && !front
            pinchRange = front ? 1...6 : 0.5...12
            offer(state == .ready && !front ? [0.5, 1, 2, 4] : [])
            return
        }
        #endif
        let authorized = await AVCaptureDevice.requestAccess(for: .video)
        guard request == generation, !Task.isCancelled else { return }
        guard authorized else { state = .denied; return }
        let setup = await device.start(front: front, zoom: lens) { [weak self] in
            self?.photoUnavailable(for: request)
        }
        guard request == generation else { return }
        flashAvailable = setup.flash
        pinchRange = setup.range
        offer(setup.lenses)
        started(setup.ready)
    }

    private func started(_ ready: Bool) {
        state = ready ? .ready : .unavailable
        // Nothing else would tell the camera screen to start it again.
        if !ready, givenBack { stops += 1 }
    }

    private func offer(_ factors: [CGFloat]) {
        lenses = factors
        pinched = nil
        if !factors.contains(lens) { lens = 1 }
        if videoID == nil { zoom = lens }
    }

    func choose(lens factor: CGFloat) {
        guard state == .ready, lenses.contains(factor), finishing == nil else { return }
        lens = factor
        pinched = nil
        show(factor)
    }

    private func show(_ factor: CGFloat) {
        zoom = factor
        #if DEBUG
        if synthetic != nil { return }
        #endif
        device.choose(lens: factor)
    }

    func pinch(to factor: CGFloat) {
        guard state == .ready, videoID == nil, finishing == nil, factor.isFinite else { return }
        let factor = min(max(factor, pinchRange.lowerBound), pinchRange.upperBound)
        guard factor != zoom else { return }
        pinched = factor == lens ? nil : factor
        show(factor)
    }

    /// Back to the lens from before the pinch.
    func endPinch() {
        guard state == .ready, pinched != nil, finishing == nil else { return }
        pinched = nil
        show(lens)
    }

    func toggleFlash() {
        guard flashAvailable, state == .ready, videoID == nil else { return }
        flashEnabled.toggle()
    }

    func zoomVideo(travel: CGFloat) {
        guard let id = videoID, finishing == nil else { return }
        let factor = base * RecordingZoom.factor(travel: travel, maximum: maximumZoom / base)
        guard factor != zoom else { return }
        zoom = factor
        #if DEBUG
        if synthetic != nil { return }
        #endif
        device.zoomVideo(id: id, factor: factor)
    }

    func flip() async {
        guard videoID == nil else { return }
        front.toggle()
        lens = 1
        await start()
    }

    func stop() {
        // stop() on the capture queue also discards any clip. Avoid restarting
        // a stopped session as part of recovery while leaving the camera.
        finishing?.cancel()
        clearVideo()
        flashEnabled = false
        flashAvailable = false
        generation = UUID()
        stops += 1
        state = .starting
        stopObservingIdleInterruptions()
        device.stop(keeping: kept?.id)
    }

    /// Stops like `stop`, but ends a recording and gives its clip to the caller. Returns nil and does
    /// nothing if there is no clip. Without `released` the clip keeps everything up to its last frame.
    /// Cancelling the task removes the clip. `lost` runs if a call or the camera interrupts first. Call
    /// `releaseKeptVideo` or `discardKeptVideo` when the clip has found its place.
    func stopKeepingVideo(released: Bool, lost: @escaping @MainActor () -> Void) -> Task<VideoDraft, Error>? {
        guard let id = videoID, recorded, kept == nil else { return nil }
        if released { releaseVideo() }
        let clip = (finishing ?? finishVideo(id)).keep()
        // An interruption may already be on its way to the main actor, so keep watching for this clip.
        kept = (id, interruptions, lost)
        interruptions = []
        finishing = nil
        #if DEBUG
        generatedVideo = nil
        #endif
        stop()
        return clip
    }

    func releaseKeptVideo() {
        kept?.interruptions.forEach(NotificationCenter.default.removeObserver)
        kept = nil
    }

    func discardKeptVideo() {
        guard let id = kept?.id else { return }
        releaseKeptVideo()
        device.cancelVideo(id: id)
    }

    func photoUnavailable(for request: UUID) {
        guard generation == request else { return }
        state = .unavailable
    }

    func capture() async throws -> Draft {
        guard state == .ready, videoID == nil else { throw PhotoCodec.Failure.invalidImage }
        // Freeze the aspect-fill viewport at shutter time, before awaiting the camera.
        let framing = surface.bounds.size
        #if DEBUG
        if synthetic != nil {
            guard let bytes = simulatedPreview.image?.jpegData(compressionQuality: 0.9) else {
                throw PhotoCodec.Failure.invalidImage
            }
            return try await Draft.prepare(bytes, framing: framing)
        }
        #endif
        let request = generation
        let bytes = try await device.capture(flash: flashEnabled)
        guard request == generation else { throw CancellationError() }
        return try await Draft.prepare(bytes, framing: framing)
    }

    func useVideoStorage(in vault: Vault) {
        cancelVideo()
        self.vault = vault
    }

    var microphone: AVAuthorizationStatus {
        #if DEBUG
        if let synthetic { return [.videoDenied, .videoLightDenied].contains(synthetic) ? .denied : .authorized }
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
        if let synthetic { return synthetic.videoQualities(front: front) }
        #endif
        let request = generation
        let available = await device.supportedVideoQualities()
        return generation == request && !Task.isCancelled ? available : []
    }

    /// The lens decides what to record. Finishing chooses the quality.
    func beginVideo(audio: Bool) async throws {
        try Task.checkCancellation()
        guard state == .ready, videoID == nil, let vault, authorized
        else { throw VideoCaptureError.interrupted }
        guard !audio || microphone == .authorized else { throw VideoCaptureError.microphone }
        let id = UUID()
        videoID = id
        called = false
        microphoneTaken = false
        observeInterruptions(id: id, audio: audio)
        do {
            let event: @MainActor @Sendable (VideoStop) -> Void = { [weak self] stop in
                guard let self, self.videoID == id else { return }
                switch stop {
                case .failed(let failure): self.interrupt(id, failure)
                case .soundLost: self.handle(.microphoneTaken, id)
                case .limit where self.finishing == nil:
                    if let onVideoLimit = self.onVideoLimit { onVideoLimit() }
                    else { self.cancelVideo() }
                case .limit: break
                }
            }
            let status: @MainActor @Sendable (RecordingStatus) -> Void = { [weak self] value in
                guard let self, self.videoID == id else { return }
                self.filmed = true
                if self.finishing == nil { self.onVideoStatus?(value) }
            }
            #if DEBUG
            if let synthetic {
                maximumZoom = 6
                if synthetic == .videoMicrophoneFailure, audio {
                    self.synthetic = .capture
                    throw VideoCaptureError.microphone
                }
                let plan: RecordingPlan = synthetic.videoQualities(front: front).contains(.uhd30) ? .automatic : .hdOnly
                let untilLimit = synthetic == .videoLimit, losingSound = synthetic == .videoSoundLost
                generatedVideo = Task {
                    do {
                        let draft = try await SyntheticScenario.record(vault.videoFiles, plan: plan, audio: audio,
                                                                       untilLimit: untilLimit, losingSound: losingSound,
                                                                       footage: synthetic.footage,
                                                                       status: status)
                        if losingSound { event(.soundLost) } else if untilLimit { event(.limit) }
                        return draft
                    } catch {
                        event(.failed(error as? VideoCaptureError ?? .invalid))
                        throw error
                    }
                }
                began = true
                return
            }
            #endif
            let maximum = try await device.beginVideo(id: id, vault: vault, audio: audio, flash: flashEnabled,
                                                      status: status, event: event)
            guard id == videoID, !Task.isCancelled else { throw CancellationError() }
            maximumZoom = maximum
            began = true
        } catch {
            if id == videoID { cancelVideo() }
            else { device.cancelVideo(id: id) }
            throw error
        }
    }

    func releaseVideo() {
        if let videoID { device.release.mark(videoID) }
    }

    private func finishVideo(_ id: UUID) -> ClipEnding {
        #if DEBUG
        let task = generatedVideo ?? Task { [device] in try await device.endVideo(id: id) }
        #else
        let task = Task { [device] in try await device.endVideo(id: id) }
        #endif
        let ending = ClipEnding(task)
        finishing = ending
        return ending
    }

    func endVideo() async throws -> VideoDraft {
        guard let id = videoID, finishing == nil else { throw CancellationError() }
        defer { if videoID == id { clearVideo() } }
        releaseVideo()
        let ending = finishVideo(id)
        let draft = try await withTaskCancellationHandler {
            try await ending.draft
        } onCancel: { ending.cancel() }
        // The app became inactive meanwhile and the clip belongs to someone else.
        if ending.isKept { throw CancellationError() }
        guard id == videoID, !Task.isCancelled else {
            draft.discard()
            throw CancellationError()
        }
        return try checked(draft)
    }

    /// Access can be withdrawn while a clip is written.
    func checked(_ draft: VideoDraft) throws -> VideoDraft {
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
        began = false
        filmed = false
        finishing = nil
        maximumZoom = 1
        zoom = base
        for observer in interruptions { NotificationCenter.default.removeObserver(observer) }
        interruptions.removeAll()
    }

    private func interrupt(_ id: UUID, _ failure: VideoCaptureError) {
        if let kept, kept.id == id { return kept.lost() }
        guard videoID == id else { return }
        cancelVideo()
        onVideoInterruption?(failure)
    }

    private enum Interruption { case lost, microphoneTaken, call }

    private func handle(_ interruption: Interruption, _ id: UUID) {
        switch interruption {
        case .lost: interrupt(id, .interrupted)
        case .call:
            // A call that never takes the microphone, such as a silenced one, does not end a recording.
            if kept?.id == id || microphoneTaken { interrupt(id, .interrupted) }
            else if videoID == id { called = true }
        case .microphoneTaken:
            if kept?.id != id, videoID != id { return }
            microphoneTaken = true
            if callInProgress() || kept == nil && !recorded { interrupt(id, .interrupted) }
            else if videoID == id, finishing == nil {
                if let onMicrophoneTaken { onMicrophoneTaken() } else { cancelVideo() }
            }
        }
    }

    private enum IdleInterruption { case lost, ended, reset }

    private func handle(_ interruption: IdleInterruption, for request: UUID) {
        // A recording has its own observers, and checks the camera when it is over.
        guard generation == request, videoID == nil else { return }
        switch interruption {
        case .lost:
            // The latest news counts. Otherwise a camera that something else keeps could be asked for without end.
            givenBack = false
            photoUnavailable(for: request)
        // The camera screen starts it again.
        case .ended:
            if state == .unavailable { stops += 1 }
            else { givenBack = true }
        case .reset: stops += 1
        }
    }

    /// Without these the last picture would stay, looking like a working camera, until someone takes a photo.
    private func observeIdleInterruptions(for request: UUID) {
        stopObservingIdleInterruptions()
        func watch(_ name: Notification.Name, as interruption: @escaping @Sendable (Notification) -> IdleInterruption?) {
            idleInterruptions.append(NotificationCenter.default.addObserver(forName: name, object: device.session, queue: nil) {
                [weak self] note in
                guard let interruption = interruption(note) else { return }
                Task { @MainActor in self?.handle(interruption, for: request) }
            })
        }
        watch(AVCaptureSession.wasInterruptedNotification) { note in
            let reason = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            return reason == AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue ? nil : .lost
        }
        watch(AVCaptureSession.interruptionEndedNotification) { _ in .ended }
        var generated = false
        #if DEBUG
        // As below, an error of the simulator's own session says nothing about the generated source.
        generated = synthetic != nil
        #endif
        watch(AVCaptureSession.runtimeErrorNotification) { [generated] note in
            // Only this one passes by itself. After another error, starting again at once could go on forever.
            if (note.userInfo?[AVCaptureSessionErrorKey] as? AVError)?.code == .mediaServicesWereReset { return .reset }
            return generated ? nil : .lost
        }
    }

    private func stopObservingIdleInterruptions() {
        idleInterruptions.forEach(NotificationCenter.default.removeObserver)
        idleInterruptions = []
    }

    private func observeInterruptions(id: UUID, audio: Bool) {
        func watch(_ name: Notification.Name, object: AnyObject? = nil,
                   as interruption: @escaping @Sendable (Notification) -> Interruption? = { _ in .lost }) {
            let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] note in
                guard let interruption = interruption(note) else { return }
                Task { @MainActor in self?.handle(interruption, id) }
            }
            interruptions.append(token)
        }
        watch(UIApplication.didEnterBackgroundNotification)
        _ = calls // Starts listening.
        watch(CallMonitor.began) { _ in .call }
        if audio {
            watch(AVAudioSession.interruptionNotification) { note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                return type == AVAudioSession.InterruptionType.ended.rawValue ? nil : .microphoneTaken
            }
        }
        watch(AVCaptureSession.wasInterruptedNotification, object: device.session) { note in
            let reason = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            return reason == AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue ? .microphoneTaken : .lost
        }
        #if DEBUG
        // The simulator's disconnected hardware session can report an error
        // asynchronously after preview setup. It isn't the generated source.
        if synthetic != nil { return }
        #endif
        watch(AVCaptureSession.runtimeErrorNotification, object: device.session)
    }
}

struct PhotoSessionStatus {
    let running: Bool
    let interrupted: Bool
    let jpegConnected: Bool

    /// Only a start asks an interrupted session to run, because the stop before it withdrew the last request. For
    /// an app in the background, Apple's header says that iOS keeps a request until the interruption ends. For
    /// other interruptions it doesn't say. When a clip ends, the last request still stands, and a new one that iOS
    /// refused with an error would count as a lost camera and cost the clip.
    func recover(starting: Bool = false, restart: () -> Self) -> Camera.State {
        let result = !running && (starting || !interrupted) ? restart() : self
        return result.running && !result.interrupted && result.jpegConnected ? .ready : .unavailable
    }
}

// After initial preview attachment, all session mutations run on queue.
private final class CaptureDevice: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let release = VideoRelease()
    private let queue = DispatchQueue(label: "mirage.camera")
    private let output = AVCapturePhotoOutput()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var pending: [Int64: CheckedContinuation<Data, Error>] = [:]
    private var recording: Recording?
    private var unavailable: (@MainActor @Sendable () -> Void)?
    private var lensZoom = LensZoom.single
    // What to go back to after a clip, or after a change of format.
    private var chosen: CGFloat = 1

    /// The combined back camera changes lens by its zoom factor alone, without a gap in a recording.
    private static func camera(front: Bool) -> AVCaptureDevice? {
        let back: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera]
        return (front ? [] : back).lazy.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }.first
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back)
    }

    /// The device must be locked for configuration.
    private func setZoom(_ shown: CGFloat, on lens: AVCaptureDevice) {
        let maximum = min(lens.activeFormat.videoMaxZoomFactor, lens.maxAvailableVideoZoomFactor)
        lens.videoZoomFactor = max(lens.minAvailableVideoZoomFactor, min(shown / lensZoom.multiplier, maximum))
    }

    private func returnToLens() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let lens, (try? lens.lockForConfiguration()) != nil else { return }
        setZoom(chosen, on: lens)
        lens.unlockForConfiguration()
    }

    func choose(lens factor: CGFloat) {
        queue.async { [self] in
            if let recording, recording.stopped || recording.recorder.drainingAudio { return }
            chosen = factor
            returnToLens()
        }
    }

    /// On the main actor until it is in the queue. Otherwise a stop that comes right after it could get there first.
    @MainActor
    func start(front: Bool, zoom: CGFloat,
               unavailable: @escaping @MainActor @Sendable () -> Void) async
        -> (ready: Bool, flash: Bool, lenses: [CGFloat], range: ClosedRange<CGFloat>) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.unavailable = nil
                discardRecording()
                if session.isRunning { session.stopRunning() }
                guard let device = Self.camera(front: front), let input = try? AVCaptureDeviceInput(device: device) else {
                    return continuation.resume(returning: (false, false, [], 1...1))
                }
                session.beginConfiguration()
                session.sessionPreset = .photo
                for old in session.inputs { session.removeInput(old) }
                if session.canAddInput(input) { session.addInput(input) }
                if session.outputs.isEmpty, session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
                guard !session.inputs.isEmpty, output.connection(with: .video) != nil else {
                    return continuation.resume(returning: (false, false, [], 1...1))
                }
                lensZoom = front ? .single : LensZoom(
                    multiplier: device.displayVideoZoomFactorMultiplier,
                    switchOvers: device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) },
                    native: device.activeFormat.secondaryNativeResolutionZoomFactors,
                    maximum: device.maxAvailableVideoZoomFactor)
                chosen = lensZoom.factors.contains(zoom) ? zoom : 1
                // A combined camera starts at its widest lens.
                returnToLens()
                rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                self.unavailable = unavailable
                let ready = checkPhotoSession(starting: true)
                let flash = ready && device.isFlashAvailable && output.supportedFlashModes.contains(.on)
                    && device.isTorchAvailable && device.isTorchModeSupported(.on)
                continuation.resume(returning: (ready, flash, lensZoom.factors, lensZoom.range(
                    minimum: device.minAvailableVideoZoomFactor,
                    maximum: min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor))))
            }
        }
    }

    /// Discards a recording, unless it is the one to keep. That one ends as a release ends it, and the
    /// lens and microphone stop as soon as its last sound has arrived.
    func stop(keeping id: UUID? = nil) {
        queue.async { [self] in
            unavailable = nil
            for item in pending.values { item.resume(throwing: CancellationError()) }
            pending.removeAll()
            rotation = nil
            guard let clip = recording, clip.id == id else {
                discardRecording()
                return stopSession()
            }
            clip.stopsSession = true
            if clip.stopped { stopSession() }
            else if !clip.recorder.drainingAudio { stopRecording(clip.recorder.recent(at: .now) ? nil : .interrupted) }
        }
    }

    /// Also when it isn't running. An interrupted session would start by itself when the interruption ends, with
    /// the camera's page long gone.
    private func stopSession() { session.stopRunning() }

    private var photoStatus: PhotoSessionStatus {
        let connection = output.connection(with: .video)
        return PhotoSessionStatus(running: session.isRunning, interrupted: session.isInterrupted,
                                  jpegConnected: connection?.isEnabled == true && connection?.isActive == true &&
                                    output.availablePhotoCodecTypes.contains(.jpeg))
    }

    // startRunning is synchronous. Recheck the actual connection after it
    // returns, including after a runtime error during writer finalization.
    @discardableResult
    private func checkPhotoSession(starting: Bool = false) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let unavailable else { return false }
        let result = photoStatus.recover(starting: starting) {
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

    func capture(flash: Bool) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard recording == nil, checkPhotoSession(), let connection = output.connection(with: .video) else {
                    return continuation.resume(throwing: PhotoCodec.Failure.invalidImage)
                }
                // The interface stays in portrait even when the phone tilts.
                // Use the preview connection's transform, including after a flip or video.
                let preview = session.connections.first { $0.videoPreviewLayer != nil }
                if let angle = preview?.videoRotationAngle ?? rotation?.videoRotationAngleForHorizonLevelCapture,
                   connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = preview?.isVideoMirrored ?? (lens?.position == .front)
                }
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                if flash, lens?.isFlashAvailable == true, output.supportedFlashModes.contains(.on) {
                    settings.flashMode = .on
                }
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

/// Why a recording ended before the shutter was released. Only a failure loses the clip.
private enum VideoStop: Sendable {
    case limit, soundLost
    case failed(VideoCaptureError)
}

// Each press gets fresh outputs. A frame already enqueued by a previous
// connection can therefore never reach the next writer.
private final class Recording {
    let id: UUID
    let video = AVCaptureVideoDataOutput()
    let sound: AVCaptureAudioDataOutput?
    let microphone: AVCaptureDeviceInput?
    let recorder: AutomaticRecorder
    let event: @MainActor @Sendable (VideoStop) -> Void
    var finish: CheckedContinuation<AutomaticRecorder, Error>?
    var stopped = false
    /// The app is inactive. Do not go back to taking photos after this clip.
    var stopsSession = false
    var changedLens = false

    init(id: UUID, audio: Bool, recorder: AutomaticRecorder,
         event: @escaping @MainActor @Sendable (VideoStop) -> Void) throws {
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
                continuation.resume(returning: Set([.uhd30, .hd30].filter { $0.format(on: lens) != nil }))
            }
        }
    }

    private func plan(for lens: AVCaptureDevice) -> (RecordingPlan, AVCaptureDevice.Format)? {
        for plan in [RecordingPlan.automatic, .hdOnly] {
            if let format = plan.source.format(on: lens) { return (plan, format) }
        }
        return nil
    }

    func beginVideo(id: UUID, vault: Vault, audio: Bool, flash: Bool,
                    status: @escaping @MainActor @Sendable (RecordingStatus) -> Void,
                    event: @escaping @MainActor @Sendable (VideoStop) -> Void) async throws -> CGFloat {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGFloat, Error>) in
            queue.async { [self] in
                do {
                    guard recording == nil, pending.isEmpty, checkPhotoSession(),
                          let lens, let (plan, format) = plan(for: lens), let rotation
                    else { throw VideoCaptureError.unsupported }
                    let interval = plan.source.frameInterval
                    let writer = try AutomaticRecorder(
                        files: vault.videoFiles, plan: plan, audio: audio,
                        angle: rotation.videoRotationAngleForHorizonLevelCapture, front: lens.position == .front,
                        released: { [release, session] in
                            // Ask the clock only after a release. It can change when the microphone does.
                            release.time(for: id).flatMap { lifted in
                                session.synchronizationClock.map { CMClock.hostTimeClock.convertTime(lifted, to: $0) }
                            }
                        },
                        status: { value in Task { @MainActor in status(value) } })
                    let clip = try Recording(id: id, audio: audio, recorder: writer, event: event)
                    recording = clip
                    try configure(clip, lens: lens, format: format, interval: interval)
                    guard session.isRunning, !session.isInterrupted, lens.activeFormat == format,
                          lens.activeVideoMinFrameDuration == interval,
                          lens.activeVideoMaxFrameDuration == interval
                    else { throw VideoCaptureError.unsupported }
                    if flash, lens.isTorchAvailable, lens.isTorchModeSupported(.on) {
                        try lens.lockForConfiguration()
                        lens.torchMode = .on
                        clip.changedLens = true
                        lens.unlockForConfiguration()
                    }
                    watchFrames(id, startBy: .now + .seconds(3))
                    continuation.resume(returning: min(format.videoMaxZoomFactor, lens.maxAvailableVideoZoomFactor)
                        * lensZoom.multiplier)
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

    // Losing a frame is normal. Losing the camera is not, and then no frame arrives to notice it.
    private func watchFrames(_ id: UUID, startBy: ContinuousClock.Instant) {
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self, let clip = self.recording, clip.id == id, !clip.stopped,
                  !clip.recorder.drainingAudio else { return }
            let live = clip.recorder.hasStarted ? clip.recorder.recent(at: .now) : .now < startBy
            if live { self.watchFrames(id, startBy: startBy) }
            else { self.stopRecording(.interrupted) }
        }
    }

    private func configure(_ clip: Recording, lens: AVCaptureDevice, format: AVCaptureDevice.Format,
                           interval: CMTime) throws {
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
        lens.activeVideoMinFrameDuration = interval
        lens.activeVideoMaxFrameDuration = interval
        setZoom(chosen, on: lens)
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

    func zoomVideo(id: UUID, factor: CGFloat) {
        queue.async { [self] in
            guard let clip = recording, clip.id == id, !clip.stopped, !clip.recorder.drainingAudio, let lens,
                  (try? lens.lockForConfiguration()) != nil else { return }
            defer { lens.unlockForConfiguration() }
            setZoom(factor, on: lens)
            clip.changedLens = true
        }
    }

    private func resetLens(_ clip: Recording) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard clip.changedLens, let lens, (try? lens.lockForConfiguration()) != nil else { return }
        defer { lens.unlockForConfiguration() }
        if lens.hasTorch, lens.isTorchModeSupported(.off) { lens.torchMode = .off }
        setZoom(chosen, on: lens)
        clip.changedLens = false
    }

    private func restorePhoto(_ clip: Recording) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !clip.stopped else { return }
        clip.stopped = true
        resetLens(clip)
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
        session.commitConfiguration()
        returnToLens() // The photo format can start at the widest lens again.
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let clip = recording, !clip.stopped, output === clip.video || output === clip.sound else { return }
        if !clip.recorder.drainingAudio, release.time(for: clip.id) != nil {
            stopRecording(clip.recorder.recent(at: .now) ? nil : .interrupted)
            guard !clip.stopped else { return }
        }
        do {
            if output === clip.video {
                if try clip.recorder.appendVideo(sampleBuffer) { stopRecording(nil) }
            } else if output === clip.sound {
                let ended = try clip.recorder.appendAudio(sampleBuffer)
                if ended || clip.recorder.drainingAudio && clip.recorder.audioComplete { stopRecording(nil) }
            }
        } catch {
            stopRecording(error as? VideoCaptureError ?? .invalid)
        }
    }

    private func stopRecording(_ failure: VideoCaptureError?) {
        guard let clip = recording else { return }
        let lifted = release.time(for: clip.id)
        if failure == nil, !clip.stopped, !clip.recorder.drainingAudio, waitForAudio(clip, until: lifted) {
            resetLens(clip)
            // Let the microphone callback run on this queue. Finish without a stalled
            // mic, and never let an old timeout stop the next clip.
            queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self, id = clip.id] in
                guard let self, let current = self.recording, current.id == id, !current.stopped else { return }
                self.stopRecording(current.recorder.drainTimedOut() ? nil : .interrupted)
            }
            return
        }
        restorePhoto(clip)
        // The clip is whole even if the camera cannot go back to taking photos, as when Siri has
        // the microphone. Losing the camera while recording is reported separately.
        if clip.stopsSession { stopSession() } else { checkPhotoSession() }
        if let finish = clip.finish {
            recording = nil
            if let failure {
                clip.recorder.cancel()
                finish.resume(throwing: failure)
            } else {
                finish.resume(returning: clip.recorder)
            }
            return
        }
        if failure != nil { discardRecording() }
        else if lifted != nil { return } // Wait for the already-requested endVideo handoff.
        let stop = failure.map(VideoStop.failed) ?? (clip.recorder.soundLost ? .soundLost : .limit)
        Task { @MainActor [event = clip.event] in event(stop) }
    }

    private func waitForAudio(_ clip: Recording, until lifted: CMTime?) -> Bool {
        // A limit or a lost microphone ended this clip, so keep all of it. Do not ask
        // the session clock, which can change when the microphone does.
        guard let lifted else { return clip.recorder.waitForAudio(until: nil) }
        guard let clock = session.synchronizationClock else { return false }
        return clip.recorder.waitForAudio(until: CMClock.hostTimeClock.convertTime(lifted, to: clock))
    }

    private func discardRecording() {
        guard let clip = recording else { return }
        restorePhoto(clip)
        if clip.stopsSession { stopSession() }
        recording = nil
        clip.recorder.cancel()
        clip.finish?.resume(throwing: CancellationError())
    }

    func cancelVideo(id: UUID) {
        queue.async { [self] in
            if recording?.id == id { discardRecording() }
            if recording == nil { checkPhotoSession() }
        }
    }

    func endVideo(id: UUID) async throws -> VideoDraft {
        let recorder: AutomaticRecorder = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let clip = recording, clip.id == id else { return continuation.resume(throwing: CancellationError()) }
                clip.finish = continuation
                // The size limit may already have started draining audio or
                // restored the photo session before the finger was lifted.
                if !clip.stopped && clip.recorder.drainingAudio { return }
                stopRecording(clip.stopped || clip.recorder.recent(at: .now) ? nil : .interrupted)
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
