import AVFoundation
import SwiftUI

extension Retention {
    var label: String {
        switch self {
        case .once: "View once"
        case .replay: "Allow one replay"
        case .saved: "Save in chat"
        }
    }

    var icon: String {
        switch self {
        case .once: "1.circle"
        case .replay: "arrow.counterclockwise"
        case .saved: "bookmark"
        }
    }
}

private struct CameraRun: Equatable {
    let live: Bool
    let clipsKept: Int
    let stops: Int
}

private extension Session {
    func cameraIsLive(for thread: ConversationID?) -> Bool {
        guard active, review == nil, kept == nil else { return false }
        if let thread { return path.last == .capture(thread) }
        return path.isEmpty && page == .camera
    }
}

struct CameraBackdrop: View {
    @Environment(Session.self) private var session
    let thread: ConversationID?

    var body: some View {
        let camera = session.camera
        ZStack {
            Color.ink
            if session.cameraIsLive(for: thread), camera.state != .denied, camera.state != .unavailable {
                CameraSurface(camera: camera)
                    .overlay { CameraShading() }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct CaptureView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var capture: Task<Void, Never>?
    @State private var state = VideoCaptureState()
    @State private var owner: UUID?
    @State private var generation: UUID?
    @State private var started: ContinuousClock.Instant?
    @State private var drag = RecordingDrag()
    @State private var travel: (zoom: CGFloat, lock: CGFloat) = (0, 0)
    @State private var remaining: Int?
    // Unknown until the lens answers.
    @State private var recordsVideo: Bool?
    @State private var silent = false
    @State private var offerSilent = false
    let thread: ConversationID?

    private var title: String? {
        switch thread {
        case .direct(let id): return session.friend(id)?.name
        case .group(let id): return session.inbox.groups.first { $0.id == id }?.title
        case nil: return nil
        }
    }

    private var camera: Camera { session.camera }
    private var live: Bool { session.cameraIsLive(for: thread) }

    var body: some View {
        Group {
            if let thread, let draft = session.review {
                ReviewView(draft: draft, replyTo: thread)
            } else {
                viewfinder
                    // A departing review must never mount the shared preview
                    // while the reply camera is coming back for a retake.
                    .background {
                        if let thread { CameraBackdrop(thread: thread) }
                    }
            }
        }
        .task(id: CameraRun(live: live, clipsKept: session.clipsKept, stops: camera.stops)) {
            if live { await restart() }
            else { cancelCapture() }
        }
        .onDisappear { cancelCapture() }
    }

    private func restart(flip: Bool = false) async {
        cancelCapture()
        recordsVideo = nil
        if flip { await camera.flip() } else { await camera.start() }
        guard live, camera.state == .ready, !Task.isCancelled else { return }
        let request = camera.generation
        let choices = await camera.supportedVideoQualities()
        if live, request == camera.generation, !Task.isCancelled { recordsVideo = !choices.isEmpty }
    }

    /// The button and two taps on the picture both come here. A capture has its owner until it's over.
    private func flip() {
        Task {
            guard live, session.cameraIdle, owner == nil, camera.state == .ready else { return }
            await restart(flip: true)
        }
    }

    private func cancelCapture() {
        guard let owner else { return }
        capture?.cancel()
        if generation == camera.generation { camera.cancelVideo() }
        clear(owner)
    }

    private func clear(_ id: UUID) {
        guard owner == id else { return }
        state.cancel(id)
        if session.captureID == id { session.captureID = nil }
        owner = nil
        generation = nil
        started = nil
        remaining = nil
        capture = nil
    }

    private var viewfinder: some View {
        let locked = state.phase == .locked
        return VStack {
            if thread != nil {
                HStack(spacing: 12) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly).buttonStyle(CircleControl())
                    Text("To \(title ?? "chat")")
                        .font(.headline).lineLimit(2)
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .background(.black.opacity(0.65), in: Capsule())
                    Spacer()
                }
                .padding()
            } else {
                Wordmark().scaleEffect(0.78)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .padding(16)
                    .allowsHitTesting(false)
            }
            if camera.state == .denied || camera.state == .unavailable {
                unavailable
            } else {
                Spacer()
                shutter
            }
        }
        // Inside the shape below, which would otherwise take its touches. A swipe would then change the
        // page and lose the clip. Behind the controls, so that these keep their own.
        .background {
            if locked { ZoomSurface(zoom: camera.zoom, lens: camera.base) { camera.zoomVideo(travel: $0) } }
            else { Color.clear.contentShape(Rectangle()).onTapGesture(count: 2, perform: flip).accessibilityHidden(true) }
        }
        .contentShape(Rectangle())
        .gesture(PinchZoom(camera: camera, enabled: owner == nil && camera.state == .ready))
    }

    private var captureButton: some View {
        let busy = owner != nil
        let recording = state.isRecording
        var voiceOverAction: (() -> Void)?
        if !busy, recordsVideo == true { voiceOverAction = { accessibleRecord() } }
        return CameraShutter(down: press, move: move, up: release, cancel: touchLost,
                             activate: { if let id = press() { release(id) } }, record: voiceOverAction)
        .accessibilityLabel(recording ? "End video" : "Take photo")
        .accessibilityHint(state.phase == .locked ? "Finish and review." :
            recording ? "Lift to finish. Slide left to lock or up to zoom." :
            "Hold to record. While recording, slide left to lock or up to zoom.")
        .overlay {
            VideoRing(recording: started != nil, preparing: busy && state.phase != .pressing || session.kept != nil)
        }
        .frame(width: 86, height: 86)
        .opacity(camera.state == .ready ? 1 : 0.35)
    }

    private var shutter: some View {
        let busy = owner != nil
        let recording = state.isRecording
        return VStack(spacing: 14) {
            if silent {
                Group {
                    if recording {
                        Label("Recording without sound", systemImage: "mic.slash.fill")
                    } else {
                        Button("Video Without Sound", systemImage: "mic.slash.fill") { silent = false }
                            .accessibilityHint("Enable the microphone for the next recording")
                            .disabled(busy)
                    }
                }
                .font(.subheadline.bold())
                .padding(10).background(.black.opacity(0.75), in: Capsule())
            }
            if let started {
                VideoElapsed(started: started, zoom: camera.zoom, secondsRemaining: remaining)
                    .allowsHitTesting(false)
            }
            // A held shutter leaves no finger for it, but a locked recording does.
            if !busy || state.phase == .locked {
                if camera.pinched != nil { ZoomReadout(camera: camera) }
                else if !camera.lenses.isEmpty { LensPicker(camera: camera) }
            }
            ZStack {
                captureButton
                if recording { RecordingLock(locked: state.phase == .locked, progress: travel.lock) }
                HStack {
                    if camera.flashAvailable {
                        Button { camera.toggleFlash() } label: {
                            Image(systemName: camera.flashEnabled ? "bolt.fill" : "bolt.slash")
                                .foregroundStyle(camera.flashEnabled ? Color.glow : .white)
                        }
                        .accessibilityLabel("Flash")
                        .accessibilityValue(camera.flashEnabled ? "On" : "Off")
                        .accessibilityHint("Use flash for photos and continuous light while recording")
                    }
                    Spacer()
                    Button("Flip camera", systemImage: "arrow.triangle.2.circlepath.camera", action: flip)
                        .accessibilityValue(camera.front ? "Front" : "Back")
                }
                .labelStyle(.iconOnly).buttonStyle(CircleControl()).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .disabled(busy)
                .opacity(recording ? 0 : 1)
            }
        }
        .disabled(camera.state != .ready)
        .padding(.horizontal, 30).padding(.bottom, 26)
        .tint(.glow)
        .alert("Microphone Unavailable", isPresented: $offerSilent) {
            Button("Record Without Sound") { silent = true }
            Button("Open Settings") {
                #if DEBUG
                if camera.synthetic != nil { return }
                #endif
                UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(camera.microphone == .authorized ?
                "Try again or choose silent video and start recording again." :
                "Allow microphone access in Settings or choose silent video and start recording again.")
        }
        .systemButtons()
    }

    private var unavailable: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(Color.glow)
                Text(camera.state == .denied ? "Camera access is off" : "Camera unavailable")
                    .font(.title2.bold())
                Text(thread == nil ? "You can still open Chats and verify friends by number." :
                    "You can still go back to Chats and send a message.")
                    .foregroundStyle(Color.muted)
                if camera.state == .denied {
                    Button("Open Settings") {
                        #if DEBUG
                        if camera.synthetic != nil { return }
                        #endif
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    }.frame(minHeight: 44)
                } else {
                    Button("Try Again") { Task { if live { await restart() } } }.frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center).padding(32)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func press() -> UUID? {
        drag = RecordingDrag()
        travel = (0, 0)
        if let owner, state.isRecording { return state.phase == .locked ? state.press() : owner }
        guard live, session.cameraIdle, camera.state == .ready else { return nil }
        if case .group(let id) = thread, session.photoReview == nil {
            guard let target = session.destination(for: id) else {
                session.alert = "Check this group before using the camera."
                return nil
            }
            session.photoReview = target
        }
        guard let id = state.press() else { return nil }
        generation = camera.generation
        session.captureID = id
        owner = id
        capture = Task {
            do { try await Task.sleep(for: VideoCaptureState.threshold) } catch { return }
            hold(id)
        }
        return id
    }

    private func current(_ id: UUID) -> Bool {
        live && session.captureID == id && owner == id && camera.generation == generation
    }

    private func accessibleRecord() {
        if let id = press() { hold(id) }
    }

    private func move(_ id: UUID, _ distance: CGSize) {
        guard current(id), state.phase != .locked else { return }
        travel = drag.update(distance)
        follow(id)
    }

    // The finger can already have moved when recording starts.
    private func follow(_ id: UUID) {
        guard state.phase == .recording else { return }
        if travel.lock == 1, state.lock(id) {
            session.lockRecording()
            RecordingLock.confirm()
        } else { camera.zoomVideo(travel: travel.zoom) }
    }

    private func hold(_ id: UUID) {
        guard current(id), state.hold(id, elapsed: VideoCaptureState.threshold) else { return }
        guard recordsVideo != false else {
            clear(id)
            session.alert = VideoCaptureError.unsupported.localizedDescription
            return
        }
        switch state.authorize(id, microphone: camera.microphone, muted: silent) {
        case .offerMuted:
            clear(id)
            offerSilent = true
        case .requestMicrophone:
            capture = Task {
                let granted = await camera.requestMicrophone()
                guard current(id) else { return }
                offerSilent = state.promptEnded(id, granted: granted) == .offerMuted
                clear(id)
            }
        case .start(let audio):
            camera.onVideoLimit = { limit(id) }
            camera.onMicrophoneTaken = { microphoneTaken(id) }
            camera.onVideoStatus = { status in update(id, status) }
            camera.onVideoInterruption = { failure in fail(id, failure) }
            capture = Task {
                guard current(id) else { return }
                do {
                    try await camera.beginVideo(audio: audio)
                    guard current(id), state.started(id) else { return }
                    follow(id)
                } catch { fail(id, error) }
            }
        default: break
        }
    }

    private func release(_ id: UUID) {
        guard current(id) else { return }
        switch state.release(id) {
        case .photo:
            capture?.cancel()
            takePhoto(id)
        case .cancel: cancelCapture()
        case .finish: finish(id)
        default: break
        }
    }

    private func touchLost(_ id: UUID) {
        guard id == owner else { return }
        switch state.touchLost(id) {
        case .cancel: cancelCapture()
        case .finish: keep(id)
        default: break
        }
    }

    private func microphoneTaken(_ id: UUID) {
        if current(id), state.limit(id) == .finish { keep(id, soundLost: true) }
    }

    /// The user did not end this recording, and the app may be about to become inactive.
    private func keep(_ id: UUID, soundLost: Bool = false) {
        if session.keepRecording(soundLost: soundLost) { cancelCapture() }
        else { fail(id, VideoCaptureError.interrupted) }
    }

    // The clock starts with the first written frame, not with the press.
    private func update(_ id: UUID, _ status: RecordingStatus) {
        guard current(id), state.phase == .starting || state.isRecording else { return }
        if started == nil { started = .now }
        remaining = status.secondsRemaining
    }

    private func limit(_ id: UUID) {
        if current(id), state.limit(id) == .finish { finish(id) }
    }

    private func fail(_ id: UUID, _ error: Error) {
        guard current(id) else { return }
        cancelCapture()
        if let failure = error as? VideoCaptureError, failure == .microphone { offerSilent = true }
        else { session.alert = ((error as? VideoCaptureError) ?? .invalid).localizedDescription }
    }

    private func finish(_ id: UUID) {
        camera.releaseVideo()
        started = nil
        remaining = nil
        capture = Task {
            guard current(id), let generation else { return }
            defer { clear(id) }
            do {
                let draft = try await camera.endVideo()
                guard current(id), !Task.isCancelled, state.finished(id) else { draft.discard(); return }
                session.finishCapture(draft, generation: generation)
            } catch { fail(id, error) }
        }
    }

    private func takePhoto(_ id: UUID) {
        let request = session.beginPhotoCapture()
        capture = Task {
            defer {
                session.endPhotoCapture(request)
                clear(id)
            }
            guard current(id) else { return }
            do {
                let draft = try await camera.capture()
                guard !Task.isCancelled, current(id) else { return }
                session.finishCapture(draft, generation: request)
            } catch {
                if current(id) && !Task.isCancelled { session.alert = "Couldn’t capture this photo. Try again." }
            }
        }
    }
}
