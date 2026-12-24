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
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.scenePhase) private var phase
    @State private var privacy = PrivacyCover()
    @State private var launch = AppLaunch()
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @State private var system = UIUserInterfaceStyle.unspecified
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
                        Button("Try Again", action: recover)
                    }
                } else { ProgressView() }
            }
            .background { WindowStyle(style: dark ? .dark : appearance.style) { system = $0 } }
            .environment(\.pageScheme, appearance.scheme(system: system))
            .tint(.glow)
            .task { await start() }
            .onOpenURL(perform: launch.open)
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL { launch.open(url) }
            }
            .onChange(of: phase, initial: true) {
                switch phase {
                case .active: recover()
                case .background: privacy.leave()
                default: privacy.cover()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                if UIApplication.shared.applicationState == .active { recover() }
            }
        }
    }

    /// Mirage opens with the camera, so it's dark until then too.
    private var dark: Bool { session?.loaded != true || session?.showsDarkPage != false }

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

extension Session {
    /// Setup, the camera, what it took and an opened snap.
    var showsDarkPage: Bool {
        if inbox.card == nil || showsSnaps { return true }
        guard inbox.username != nil else { return false }
        if case .capture = path.last { return true }
        return path.isEmpty && (page == .camera || review != nil)
    }
}

private struct RootView: View {
    @Bindable var session: Session

    var body: some View {
        ZStack {
            if session.inbox.card == nil {
                SetupView().alwaysDark()
            } else if session.inbox.username == nil {
                UsernameView()
            } else {
                NavigationStack(path: $session.path) {
                    HomeView()
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationDestination(for: Screen.self) { page in
                            destination(page)
                        }
                }
                .disabled(session.showsSnaps || session.saves.showsCard)
                .accessibilityHidden(session.showsSnaps || session.saves.showsCard)
                .allowsHitTesting(!session.saves.covers)
                if session.showsSnaps {
                    SnapView().alwaysDark()
                        .disabled(session.saves.showsCard)
                        .accessibilityHidden(session.saves.showsCard)
                        .allowsHitTesting(!session.saves.covers)
                }
                SaveStatus()
            }
        }
        .task(id: session.readyFriendLinkID) { await session.reviewFriendLink() }
        .tint(.glow)
        // Nothing can appear over an open story, so this waits until it has closed.
        .alert(Binding { session.stories.isOnScreen ? nil : session.alert } set: { session.alert = $0 })
    }

    @ViewBuilder private func destination(_ page: Screen) -> some View {
        if case .capture(let thread) = page {
            CaptureView(thread: thread).alwaysDark().toolbar(.hidden, for: .navigationBar)
        } else {
            Group {
                switch page {
                case .capture: EmptyView()
                case .add: FriendLinkView()
                case .settings: SettingsView()
                case .storySettings: StorySettingsView()
                case .storyAudience: StoryAudienceView()
                case .inPerson: InPersonView()
                case .reviewLink: FriendLinkReview()
                case .conversation(let thread): ConversationView(thread: thread)
                case .newGroup: GroupPicker()
                case .addMembers(let id): GroupPicker(id: id)
                case .groupDetails(let id): GroupDetailsView(id: id)
                case .member(let group, let peer): ProfileView(id: peer, group: group)
                case .profile(let id): ProfileView(id: id)
                }
            }
            .followsAppearance()
        }
    }
}

/// An opened snap. A tap closes it, and from Chats shows the next one.
struct SnapView: View {
    @Environment(Session.self) private var session

    var body: some View {
        ZStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image = session.viewer.image {
                    named(Image(image, scale: 1, label: Text("Opened snap"))
                        .resizable().scaledToFit())
                        .onAppear { session.viewer.didDisplay() }
                        // Every snap has to appear by itself, or its timer would not start.
                        .id(session.viewer.appearance)
                } else if let video = session.viewer.video {
                    named(VideoSurface(video: video).accessibilityLabel("Opened video"))
                        .overlay { text(on: video) }
                        .ignoresSafeArea()
                        .task { await video.play() }
                        .onDisappear { video.stop() }
                        .id(ObjectIdentifier(video))
                    if session.viewer.isWaitingForFrame { ProgressView().tint(.white) }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { session.viewer.tap() }
            VStack {
                HStack {
                    if let item = session.viewer.savedItem {
                        Button { Task { await session.saveItem(item) } } label: {
                            SaveIcon(saved: session.saves.confirms(item))
                        }
                        .accessibilityLabel("Save to camera roll").buttonStyle(CircleControl())
                        .disabled(session.saves.busy)
                    }
                    Spacer()
                    Button("Close", systemImage: "xmark") { session.closeSnap() }
                        .labelStyle(.iconOnly).buttonStyle(CircleControl())
                        .opacity(session.closeRequested ? 0.45 : 1)
                        .accessibilityValue(session.closeRequested ? "Closing" : "")
                }
                Spacer()
            }.padding()
        }
        .accessibilityAction(.escape) { session.closeSnap() }
    }

    private func text(on video: VideoPlayer) -> some View {
        GeometryReader { geometry in
            if let picture = video.picture {
                let marks = session.viewer.marks, frame = VideoFraming.frame(for: picture, in: geometry.size)
                if let drawing = marks.drawing { DrawingOverlay(drawing: drawing, picture: frame).accessibilityHidden(true) }
                if let caption = marks.caption { named(CaptionOverlay(caption: caption, picture: frame, label: "Text on video")) }
            }
        }
    }

    /// VoiceOver also finds Next on the snap. Close is the button.
    @ViewBuilder private func named(_ snap: some View) -> some View {
        if session.inSnapSequence {
            snap.accessibilityAddTraits(.isButton)
                .accessibilityHint("Shows the next snap, or returns to Chats")
                .accessibilityAction { session.viewer.tap() }
                .accessibilityAction(named: "Next") { session.viewer.tap() }
        } else { snap }
    }
}
