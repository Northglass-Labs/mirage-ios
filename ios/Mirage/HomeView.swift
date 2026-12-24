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

    var body: some View {
        @Bindable var session = session
        // Remove the pager during review so no swipe can dismiss a draft.
        if session.path.isEmpty, let draft = session.review {
            ReviewView(draft: draft, replyTo: nil)
        } else {
            VStack(spacing: 0) {
                TabView(selection: $session.page) {
                    ChatsView().background(Color.ink).tag(HomePage.chats)
                    CaptureView(thread: nil).tag(HomePage.camera)
                    StoriesView().background(Color.ink).tag(HomePage.stories)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                TabBar(page: $session.page, unread: unread, camera: cameraState)
                    // Inside the frame, so that the bar itself reaches the bottom of the screen.
                    .ignoresSafeArea(.container, edges: .bottom)
                    .frame(height: TabBar.height)
                // They keep their place, so the shutter stays under the finger.
                .opacity(session.recordingLocked ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: session.recordingLocked)
                .allowsHitTesting(!session.recordingLocked)
                .accessibilityHidden(session.recordingLocked)
            }
            // Page views clip at their bounds. Only the controls belong inside
            // the pager, so the feed can extend under both the tabs and status bar.
            .background { CameraBackdrop(thread: nil) }
        }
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

/// The system's tab bar. SwiftUI has it only for pages that can't be swiped.
private struct TabBar: UIViewRepresentable {
    /// Above the safe area, which the bar fills by itself.
    static let height: CGFloat = 49

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var page: HomePage
    let unread: Int
    let camera: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITabBar {
        let bar = UITabBar()
        bar.items = HomePage.allCases.map { page in
            let item = UITabBarItem(title: page.rawValue, image: UIImage(systemName: page.icon),
                                    selectedImage: UIImage(systemName: page.icon + ".fill"))
            item.badgeColor = UIColor(Color.glow)
            item.setBadgeTextAttributes([.foregroundColor: UIColor(Color.ink)], for: .normal)
            return item
        }
        bar.tintColor = UIColor(Color.glow)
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
        VStack(alignment: .leading) {
            Text("Stories").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 22).padding(.top, 16)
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
        }
    }
}
