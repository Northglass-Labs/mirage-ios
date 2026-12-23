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
                HStack(spacing: 6) {
                    ForEach(HomePage.allCases, id: \.self) { page in
                        control(page)
                    }
                }
                .padding(6)
                .background(.white.opacity(0.055), in: Capsule())
                .background(Color.ink.opacity(0.78), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.14)))
                .padding(.horizontal, 22).padding(.vertical, 8)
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

    private func control(_ page: HomePage) -> some View {
        let selected = session.page == page
        let count = page == .chats ? unread : 0
        return Button {
            withAnimation(reduceMotion ? nil : .snappy) { session.page = page }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: page.icon)
                    .font(.title3.weight(.semibold))
                    .symbolVariant(selected ? .fill : .none)
                    .overlay(alignment: .topTrailing) {
                        if count > 0 {
                            Text(count > 99 ? "99+" : "\(count)")
                                .font(.caption2.bold()).monospacedDigit()
                                .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                                .background(Color.glow, in: Capsule()).foregroundStyle(Color.ink)
                                .offset(x: 17, y: -4)
                        }
                    }
                Text(page.rawValue).font(.caption.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.vertical, 4)
            .foregroundStyle(selected ? Color.glow : .muted)
            .background(selected ? Color.lagoon : .clear, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(page.rawValue)
        .accessibilityValue(page == .camera ? cameraState : count > 0 ? "\(count) unread" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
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
