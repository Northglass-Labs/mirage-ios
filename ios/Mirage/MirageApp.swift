import SwiftUI

@main
struct MirageApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var privacy = PrivacyCover()
    @State private var session: Session?
    @State private var failed = false

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color.ink.ignoresSafeArea()
                if let session, session.loaded {
                    RootView(session: session).environment(session)
                } else if failed || session?.alert != nil {
                    ContentUnavailableView {
                        Label("Mirage is locked", systemImage: "lock")
                    } description: {
                        Text("Set a device passcode, unlock this iPhone and check your storage and relay configuration.")
                    } actions: {
                        Button("Try again") {
                            Task {
                                if let session { await session.refresh() }
                                else { await start() }
                            }
                        }
                    }
                } else { ProgressView() }
            }
            .preferredColorScheme(.dark)
            .tint(.glow)
            .task { await start() }
            .onChange(of: phase, initial: true) {
                if phase == .active { privacy.reveal() } else { privacy.cover() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                if UIApplication.shared.applicationState == .active { privacy.reveal() }
            }
        }
    }

    private func start() async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
           SyntheticScenario.requested == nil { return }
        #endif
        do {
            failed = false
            let app = try await Session.make()
            privacy.session = app
            session = app
            if UIApplication.shared.applicationState == .active { privacy.reveal() }
        } catch { failed = true }
    }
}

private struct RootView: View {
    @Bindable var session: Session

    var body: some View {
        ZStack {
            // The camera tab reserves space for its controls. Review uses the full window.
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { session.camera.reviewSize = $0 }
                .ignoresSafeArea()
            if session.inbox.card == nil {
                SetupView()
            } else {
                NavigationStack(path: $session.path) {
                    HomeView()
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationDestination(for: Screen.self) { page in
                            switch page {
                            case .capture(let thread):
                                CaptureView(thread: thread).toolbar(.hidden, for: .navigationBar)
                            case .add: AddFriendView()
                            case .conversation(let thread): ConversationView(thread: thread)
                            case .newGroup: GroupPicker()
                            case .addMembers(let id): GroupPicker(id: id)
                            case .groupDetails(let id): GroupDetailsView(id: id)
                            case .groupVerification(let group, let peer): VerificationView(id: peer, group: group)
                            case .verify(let id): VerificationView(id: id)
                            }
                        }
                }
                .disabled(session.viewer.image != nil)
                .accessibilityHidden(session.viewer.image != nil)
                if let image = session.viewer.image {
                    Color.black.ignoresSafeArea()
                    Image(image, scale: 1, label: Text("Opened snap"))
                        .resizable().scaledToFit()
                        .onAppear { session.viewer.didDisplay() }
                    VStack {
                        HStack {
                            Spacer()
                            Button("Close", systemImage: "xmark") { session.viewer.dismiss() }
                                .labelStyle(.iconOnly).buttonStyle(CircleControl())
                        }
                        Spacer()
                    }.padding()
                }
            }
        }
        .alert("Mirage", isPresented: Binding(get: { session.alert != nil }, set: { if !$0 { session.alert = nil } })) {
            Button("OK") { session.alert = nil }
        } message: { Text(session.alert ?? "") }
    }
}
