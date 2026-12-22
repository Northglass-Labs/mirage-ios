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

struct CaptureView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var capture: Task<Void, Never>?
    let thread: ConversationID?

    private var title: String? {
        switch thread {
        case .direct(let id): return session.friend(id)?.name
        case .group(let id): return session.inbox.groups.first { $0.id == id }?.title
        case nil: return nil
        }
    }

    private var camera: Camera { session.camera }
    private var live: Bool {
        guard session.active, session.draft == nil else { return false }
        if let thread { return session.path.last == .capture(thread) }
        return session.path.isEmpty && session.page == .camera
    }

    var body: some View {
        Group {
            if let thread, let draft = session.draft {
                ReviewView(draft: draft, replyTo: thread)
            } else {
                viewfinder
            }
        }
        .background(Color.ink.ignoresSafeArea())
        .task(id: live) {
            if live { await camera.start() }
            else { cancelCapture() }
        }
        .onDisappear { cancelCapture() }
    }

    private func cancelCapture() {
        capture?.cancel()
        capture = nil
    }

    private var viewfinder: some View {
        ZStack {
            if live && camera.state != .denied && camera.state != .unavailable {
                #if DEBUG
                if camera.synthetic != nil { Horizon().ignoresSafeArea() }
                else { CameraSurface(camera: camera).ignoresSafeArea() }
                #else
                CameraSurface(camera: camera).ignoresSafeArea()
                #endif
                LinearGradient(colors: [.black.opacity(0.55), .clear, .clear, .ink.opacity(0.88)],
                               startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            }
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
                    }
                    .padding()
                } else {
                    Wordmark().scaleEffect(0.78).padding(.top, 16)
                }
                if camera.state == .denied || camera.state == .unavailable {
                    unavailable
                } else {
                    Spacer()
                    shutter
                }
            }
        }
    }

    private var shutter: some View {
        Button(action: takePhoto) {
            Circle().fill(.white).padding(8)
                .overlay(Circle().strokeBorder(Color.glow, lineWidth: 4))
                .frame(width: 86, height: 86)
                .overlay { if capture != nil { ProgressView().tint(.ink) } }
                .opacity(camera.state == .ready ? 1 : 0.35)
        }
        .accessibilityLabel("Take photo")
        .frame(maxWidth: .infinity)
        .overlay(alignment: .trailing) {
            Button("Flip camera", systemImage: "arrow.triangle.2.circlepath.camera") {
                Task { if live { await camera.flip() } }
            }
            .accessibilityValue(camera.front ? "Front" : "Back")
            .labelStyle(.iconOnly)
            .buttonStyle(CircleControl())
        }
        .disabled(camera.state != .ready || capture != nil)
        .padding(.horizontal, 30).padding(.bottom, 26)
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
                    Button("Try again") { Task { if live { await camera.start() } } }.frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center).padding(32)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func takePhoto() {
        guard live, capture == nil else { return }
        if case .group(let id) = thread, session.photoReview == nil {
            guard let target = session.destination(for: id) else {
                session.alert = "Check this group before taking a photo."
                return
            }
            session.photoReview = target
        }
        let request = camera.generation
        capture = Task {
            defer { if !Task.isCancelled { capture = nil } }
            do {
                let draft = try await Draft.prepare(camera.capture(), framing: camera.reviewSize)
                guard !Task.isCancelled, live else { return }
                session.finishCapture(draft, generation: request)
            } catch {
                if live && !Task.isCancelled { session.alert = "Couldn’t capture this photo. Try again." }
            }
        }
    }
}
