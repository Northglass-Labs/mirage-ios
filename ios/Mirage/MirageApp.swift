import SwiftUI

@MainActor @Observable
final class AppLaunch {
    private let make: @MainActor () async throws -> Session
    private var launchLink: URL?
    private var loading = false
    private var recoveryRequested = false
    private(set) var session: Session?
    private(set) var failed = false

    init(make: @escaping @MainActor () async throws -> Session = { try await Session.make() }) {
        self.make = make
    }

    func open(_ url: URL) {
        if let session { session.openFriendLink(url) }
        else { launchLink = url.absoluteString.utf8.count <= 1024 ? url : nil }
    }

    func start() async {
        guard session == nil, !loading else { return }
        loading = true
        defer { loading = false }
        repeat {
            failed = false
            recoveryRequested = false
            do {
                let app = try await make()
                session = app
                if let launchLink {
                    app.openFriendLink(launchLink)
                    self.launchLink = nil
                }
            } catch { failed = true }
        } while failed && recoveryRequested
    }

    func recover() async {
        if loading { recoveryRequested = true }
        else if failed { await start() }
        else if let session, !session.loaded, session.alert != nil {
            session.alert = nil
            await session.refresh()
        }
    }
}

@main
struct MirageApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var privacy = PrivacyCover()
    @State private var launch = AppLaunch()
    private var session: Session? { launch.session }

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color.ink.ignoresSafeArea()
                if let session, session.loaded {
                    RootView(session: session).environment(session)
                } else if launch.failed || session?.alert != nil {
                    ContentUnavailableView {
                        Label("Mirage is locked", systemImage: "lock")
                    } description: {
                        Text("Set a device passcode, unlock this iPhone and check your storage and relay configuration.")
                    } actions: {
                        Button("Try again", action: recover)
                    }
                } else { ProgressView() }
            }
            .preferredColorScheme(.dark)
            .tint(.glow)
            .task { await start() }
            .onOpenURL(perform: launch.open)
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL { launch.open(url) }
            }
            .onChange(of: phase, initial: true) {
                if phase == .active { recover() } else { privacy.cover() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                if UIApplication.shared.applicationState == .active { recover() }
            }
        }
    }

    private func recover() {
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        privacy.reveal()
        Task {
            await launch.recover()
            privacy.session = launch.session
            if UIApplication.shared.applicationState == .active { privacy.reveal() }
        }
    }

    private func start() async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
           SyntheticScenario.requested == nil { return }
        #endif
        await launch.start()
        privacy.session = launch.session
        if UIApplication.shared.applicationState == .active { privacy.reveal() }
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
                            case .add: FriendLinkView()
                            case .inPerson: InPersonView()
                            case .reviewLink: FriendLinkReview()
                            case .conversation(let thread): ConversationView(thread: thread)
                            case .newGroup: GroupPicker()
                            case .addMembers(let id): GroupPicker(id: id)
                            case .groupDetails(let id): GroupDetailsView(id: id)
                            case .groupVerification(let group, let peer): VerificationView(id: peer, group: group)
                            case .verify(let id): VerificationView(id: id)
                            }
                        }
                }
                .disabled(session.viewer.isPresenting)
                .accessibilityHidden(session.viewer.isPresenting)
                if session.viewer.isPresenting {
                    Color.black.ignoresSafeArea()
                    if let image = session.viewer.image {
                        Image(image, scale: 1, label: Text("Opened snap"))
                            .resizable().scaledToFit()
                            .onAppear { session.viewer.didDisplay() }
                    } else if let video = session.viewer.video {
                        VideoSurface(video: video)
                            .id(ObjectIdentifier(video))
                            .ignoresSafeArea()
                            .accessibilityLabel("Opened video")
                            .task { await video.play() }
                            .onDisappear { video.stop() }
                    }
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
        .task(id: session.readyFriendLinkID) { await session.reviewFriendLink() }
        .alert("Mirage", isPresented: Binding(get: { session.alert != nil }, set: { if !$0 { session.alert = nil } })) {
            Button("OK") { session.alert = nil }
        } message: { Text(session.alert ?? "") }
    }
}
