import SwiftUI

enum HomePage: String, CaseIterable {
    case chats = "Chats", camera = "Camera", stories = "Stories"

    var icon: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right"
        case .camera: "camera"
        case .stories: "rectangle.stack"
        }
    }
}

struct HomeView: View {
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How far to the right Chats and Stories are, also while swiping.
    @State private var places: [HomePage: CGFloat] = [:]

    var body: some View {
        @Bindable var session = session
        // Remove the pager during review so no swipe can dismiss a draft.
        if session.path.isEmpty, let draft = session.review {
            ReviewView(draft: draft, replyTo: nil).alwaysDark()
        } else {
            ZStack(alignment: .bottom) {
                TabView(selection: $session.page) {
                    BarPage(title: "Chats", leading: [settings], trailing: [newGroup, addFriend]) { ChatsView() }
                        .ignoresSafeArea().followsAppearance()
                        .tracked(.chats, in: $places).tag(HomePage.chats)
                    CaptureView(thread: nil).safeAreaPadding(.bottom, TabBar.height).alwaysDark()
                        .background { FullHeightPager() }.tag(HomePage.camera)
                    BarPage(title: "Stories") { StoriesView() }
                        .ignoresSafeArea().followsAppearance()
                        .tracked(.stories, in: $places).tag(HomePage.stories)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea(.container)
                TabBar(page: $session.page, unread: unread, camera: cameraState)
                    // Inside the frame, so that the bar itself reaches the bottom of the screen.
                    .ignoresSafeArea(.container, edges: .bottom)
                    .frame(height: TabBar.height)
                    // It keeps its place, so the shutter stays under the finger.
                    .opacity(session.recordingLocked ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: session.recordingLocked)
                    .allowsHitTesting(!session.recordingLocked)
                    .accessibilityHidden(session.recordingLocked)
            }
            // The camera's picture stays where it is while its controls move with the pager.
            .background {
                CameraBackdrop(thread: nil).alwaysDark()
                // Behind the bars too, and moving with its page, so neither ever shows the other's color.
                GeometryReader { geometry in
                    ForEach([HomePage.chats, .stories], id: \.self) { page in
                        Color.ink.followsAppearance()
                            .offset(x: places[page] ?? (page == session.page ? 0 : geometry.size.width))
                    }
                }
                .ignoresSafeArea()
            }
        }
    }

    private var settings: BarButton { BarButton(title: "Settings", icon: "gearshape") { open(.settings) } }
    private var newGroup: BarButton { BarButton(title: "New Group", icon: "person.2.badge.plus") { open(.newGroup) } }
    private var addFriend: BarButton { BarButton(title: "Add Friend", icon: "person.badge.plus") { open(.add) } }

    /// Once, however fast somebody taps.
    private func open(_ screen: Screen) {
        if session.path.isEmpty { session.path = [screen] }
    }

    private var unread: Int {
        let direct = session.inbox.activity.values.reduce(0) { $0 + $1.unread }
        return session.inbox.groupActivity.values.reduce(direct) { $0 + $1.unread }
    }

    private var cameraState: String {
        switch session.camera.state {
        case .ready: "Ready"
        case .denied: "Access denied"
        case .unavailable: "Unavailable"
        case .starting: session.page == .camera ? "Starting" : "Off"
        }
    }
}

private struct BarButton {
    let title: String
    let icon: String
    let action: () -> Void

    @MainActor var item: UIBarButtonItem {
        let action = UIAction(title: title, image: UIImage(systemName: icon)) { [action] _ in action() }
        let item = UIBarButtonItem(primaryAction: action)
        // With an image, the bar doesn't show or say the title by itself.
        item.accessibilityLabel = title
        return item
    }
}

/// A page with the system's navigation bar. SwiftUI never shows one for a stack inside another stack,
/// and the outer one has to cover the tab bar.
private struct BarPage<Content: View>: UIViewControllerRepresentable {
    @Environment(Session.self) private var session
    let title: String
    var leading: [BarButton] = []
    var trailing: [BarButton] = []
    @ViewBuilder let content: Content

    struct Root: View {
        let content: Content
        let session: Session
        let environment: EnvironmentValues

        var body: some View {
            content.environment(session).environment(\.pageScheme, environment.pageScheme)
                .environment(\.colorScheme, environment.colorScheme).tint(.glow).disabled(!environment.isEnabled)
        }
    }

    private func root(_ context: Context) -> Root {
        Root(content: content, session: session, environment: context.environment)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let page = UIHostingController(rootView: root(context)), controller = UINavigationController(rootViewController: page)
        page.view.backgroundColor = .clear
        page.navigationItem.title = title
        page.navigationItem.largeTitleDisplayMode = .always
        page.navigationItem.leftBarButtonItems = leading.map(\.item)
        // UIKit starts at the edge.
        page.navigationItem.rightBarButtonItems = trailing.reversed().map(\.item)
        controller.view.backgroundColor = .clear
        controller.navigationBar.prefersLargeTitles = true
        controller.navigationBar.tintColor = Tone.glow.color
        // Lists end above the tab bar and scroll below it.
        page.additionalSafeAreaInsets.bottom = TabBar.height
        return controller
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {
        (controller.viewControllers.first as? UIHostingController<Root>)?.rootView = root(context)
        // In a pager, iOS 26 leaves the controller and its content with the look they started with.
        controller.view.overrideUserInterfaceStyle = UIUserInterfaceStyle(context.environment.colorScheme)
    }
}

/// Until the first swipe, the system's pager keeps its pages out of the safe area and tells them that
/// there is none.
private struct FullHeightPager: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var view = superview
            while let next = view {
                if let pager = next as? UIScrollView, pager.isPagingEnabled {
                    pager.contentInsetAdjustmentBehavior = .never
                    return
                }
                view = next.superview
            }
        }
    }
}

private extension View {
    func tracked(_ page: HomePage, in places: Binding<[HomePage: CGFloat]>) -> some View {
        background { FullHeightPager() }.onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { places.wrappedValue[page] = $0 }
    }
}

/// The system's tab bar. SwiftUI has it only for pages that can't be swiped.
private struct TabBar: UIViewRepresentable {
    /// Above the safe area, which the bar fills by itself.
    static let height: CGFloat = 49

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageScheme) private var scheme
    @Binding var page: HomePage
    let unread: Int
    let camera: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITabBar {
        let bar = UITabBar()
        bar.items = HomePage.allCases.map { page in
            UITabBarItem(title: page.rawValue, image: UIImage(systemName: page.icon),
                         selectedImage: UIImage(systemName: page.icon + ".fill"))
        }
        bar.tintColor = Tone.glow.color
        bar.delegate = context.coordinator
        return bar
    }

    /// The bar asks for its height without the safe area, which would leave a gap below it.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITabBar, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: Self.height))
    }

    func updateUIView(_ bar: UITabBar, context: Context) {
        context.coordinator.choose = { page in
            withAnimation(reduceMotion ? nil : .snappy) { self.page = page }
        }
        // Dark below the camera.
        bar.overrideUserInterfaceStyle = page == .camera ? .dark : UIUserInterfaceStyle(scheme)
        for (item, page) in zip(bar.items ?? [], HomePage.allCases) {
            if page == self.page, bar.selectedItem !== item { bar.selectedItem = item }
            if page == .chats { item.badgeValue = unread == 0 ? nil : unread > 99 ? "99+" : "\(unread)" }
            if page == .camera { item.accessibilityValue = camera }
        }
    }

    final class Coordinator: NSObject, UITabBarDelegate {
        var choose: (HomePage) -> Void = { _ in }

        func tabBar(_ bar: UITabBar, didSelect item: UITabBarItem) {
            guard let index = bar.items?.firstIndex(of: item) else { return }
            choose(HomePage.allCases[index])
        }
    }
}

private struct StoriesView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Horizon()
                    .frame(width: 200, height: 200)
                    .clipShape(Circle())
                    .padding(9)
                    .overlay {
                        Circle().stroke(
                            AngularGradient(colors: [.glow, .violet, .blush, .glow], center: .center),
                            style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [161, 10]))
                            .rotationEffect(.degrees(-45))
                    }
                    .shadow(color: .glow.opacity(0.15), radius: 42)
                    .padding(.bottom, 20)
                Text("Private stories are coming").font(.title2.bold())
                Text("Soon you’ll be able to share moments with just the friends you choose.")
                    .foregroundStyle(Color.muted).lineSpacing(3)
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .padding(32)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .background(Color.ink.ignoresSafeArea())
    }
}
