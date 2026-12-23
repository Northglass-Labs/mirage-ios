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

private extension Session {
    func cameraIsLive(for thread: ConversationID?) -> Bool {
        guard active, review == nil else { return false }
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
    @State private var travel: CGFloat = 0
    @State private var supported: Set<VideoQuality> = []
    @State private var choosingQuality = false
    @State private var savingQuality = false
    @State private var silent = false
    @State private var offerSilent = false
    let thread: ConversationID?

    private var quality: VideoQuality? {
        if let preference = session.inbox.videoQuality {
            return supported.contains(preference) ? preference : nil
        }
        return VideoQuality.allCases.first(where: supported.contains)
    }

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
        .task(id: live) {
            if live { await restart() }
            else { cancelCapture() }
        }
        .onDisappear { cancelCapture() }
    }

    private func restart(flip: Bool = false) async {
        cancelCapture()
        supported = []
        if flip { await camera.flip() } else { await camera.start() }
        guard live, camera.state == .ready, !Task.isCancelled else { return }
        let request = camera.generation
        let choices = await camera.supportedVideoQualities()
        if live, request == camera.generation, !Task.isCancelled { supported = choices }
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
        travel = 0
        capture = nil
    }

    private var settings: some View {
        Button("Camera settings", systemImage: "gearshape") { choosingQuality = true }
            .labelStyle(.iconOnly).buttonStyle(CircleControl())
            .accessibilityValue(quality?.label ?? "Video unavailable")
            .accessibilityHint("Choose video quality")
            .disabled(owner != nil || savingQuality)
            .opacity(owner == nil ? 1 : 0)
    }

    private var viewfinder: some View {
        VStack {
            if thread != nil {
                HStack(spacing: 12) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly).buttonStyle(CircleControl())
                    Text("To \(title ?? "chat")")
                        .font(.headline).lineLimit(2)
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .background(.black.opacity(0.65), in: Capsule())
                    Spacer()
                    if camera.state == .ready { settings }
                }
                .padding()
            } else {
                Wordmark().scaleEffect(0.78)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .overlay(alignment: .trailing) {
                        if camera.state == .ready { settings }
                    }
                    .padding(16)
            }
            if camera.state == .denied || camera.state == .unavailable {
                unavailable
            } else {
                Spacer()
                shutter
            }
        }
    }

    private var captureButton: some View {
        let busy = owner != nil
        let recording = state.phase == .recording
        var voiceOverAction: (() -> Void)?
        if !busy, quality != nil { voiceOverAction = { accessibleRecord() } }
        return CameraShutter(down: { recording ? owner : press() }, move: move, up: release, cancel: { id in
            if id == owner { cancelCapture() }
        }, activate: {
            if let id = owner, recording { release(id) }
            else if let id = press() { release(id) }
        }, record: voiceOverAction)
        .accessibilityLabel(recording ? "End video" : "Take photo")
        .accessibilityHint(recording ? "Lift to finish or slide up to zoom." :
            "Hold to record up to 60 seconds. Slide up to zoom.")
        .overlay { VideoRing(started: started, preparing: busy && state.phase != .pressing) }
        .frame(width: 86, height: 86)
        .opacity(camera.state == .ready ? 1 : 0.35)
    }

    private var shutter: some View {
        let busy = owner != nil
        let recording = state.phase == .recording
        return VStack(spacing: 14) {
            if let preference = session.inbox.videoQuality, quality == nil {
                Text("\(preference.label) is unavailable on this camera.")
                    .font(.subheadline).multilineTextAlignment(.center)
                    .padding(10).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
            }
            if silent {
                Group {
                    if recording {
                        Label("Recording without sound", systemImage: "mic.slash.fill")
                    } else {
                        Button("Video without sound", systemImage: "mic.slash.fill") { silent = false }
                            .accessibilityHint("Enable the microphone for the next recording")
                            .disabled(busy)
                    }
                }
                .font(.subheadline.bold())
                .padding(10).background(.black.opacity(0.75), in: Capsule())
            }
            if let started {
                VideoElapsed(started: started, zoom: camera.zoom)
            }
            ZStack {
                captureButton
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
                    Button("Flip camera", systemImage: "arrow.triangle.2.circlepath.camera") {
                        Task { if live, session.cameraIdle { await restart(flip: true) } }
                    }
                    .accessibilityValue(camera.front ? "Front" : "Back")
                }
                .labelStyle(.iconOnly).buttonStyle(CircleControl()).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .disabled(busy)
                .opacity(recording ? 0 : 1)
            }
        }
        .disabled(camera.state != .ready || savingQuality)
        .padding(.horizontal, 30).padding(.bottom, 26)
        .sheet(isPresented: $choosingQuality) {
            VideoQualityPicker(supported: supported, selected: quality) { choice in
                savingQuality = true
                Task {
                    defer { savingQuality = false }
                    do { try await session.setVideoQuality(choice) }
                    catch { if live { session.alert = "Couldn’t save video quality. Try again." } }
                }
            }
        }
        .alert("Microphone unavailable", isPresented: $offerSilent) {
            Button("Record without sound") { silent = true }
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
                    Button("Try again") { Task { if live { await restart() } } }.frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center).padding(32)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func press() -> UUID? {
        guard live, session.cameraIdle, !savingQuality, camera.state == .ready else { return nil }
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

    private func move(_ id: UUID, _ distance: CGFloat) {
        guard current(id) else { return }
        if state.phase == .recording { camera.zoomVideo(travel: distance) }
        else { travel = distance }
    }

    private func hold(_ id: UUID) {
        guard current(id), state.hold(id, elapsed: VideoCaptureState.threshold) else { return }
        guard let quality else { clear(id); choosingQuality = true; return }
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
            camera.onVideoInterruption = { failure in fail(id, failure) }
            capture = Task {
                guard current(id) else { return }
                do {
                    try await camera.beginVideo(quality: quality, audio: audio)
                    guard current(id), state.started(id) else { return }
                    started = .now
                    camera.zoomVideo(travel: travel)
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
