import SwiftUI
import XCTest
@testable import Mirage

/// A screen can keep its status items in a column at one side, as an iPhone Duo does. The safe area then ends
/// there, but every page still goes from edge to edge.
@MainActor
final class HomePagerTests: XCTestCase {
    private var namespace = UUID()
    private var window: UIWindow?
    private var session: Session!

    override func tearDown() async throws {
        session?.leave()
        window?.isHidden = true
        window = nil
        session = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    // MARK: Stage

    private enum Side: CaseIterable {
        case right, left, none

        var insets: UIEdgeInsets {
            UIEdgeInsets(top: 0, left: self == .left ? 47 : 0, bottom: 0, right: self == .right ? 47 : 0)
        }
    }

    private struct Layout: Equatable {
        /// On the screen.
        var page, bar: CGRect
        /// What the page keeps free for the status items.
        var insets: UIEdgeInsets
    }

    private func launch(_ page: HomePage, _ side: Side) async throws {
        namespace = UUID()
        session = try await SyntheticScenario.capture.session(namespace: namespace)
        session.page = page
        session.active = true // Without a sync.
        await session.refresh()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), home = UIHostingController(rootView: HomeView().environment(session!))
        home.additionalSafeAreaInsets = side.insets
        window.rootViewController = home
        window.isHidden = false
        self.window = window
    }

    private func find<T: UIView>(_ type: T.Type, in view: UIView, where fits: (T) -> Bool = { _ in true }) -> T? {
        if let match = view as? T, fits(match) { return match }
        for child in view.subviews { if let match = find(type, in: child, where: fits) { return match } }
        return nil
    }

    private func layout(of page: HomePage) -> Layout? {
        guard let window, let bar = find(UITabBar.self, in: window),
              let pager = find(UICollectionView.self, in: window, where: \.isPagingEnabled),
              let index = HomePage.allCases.firstIndex(of: page),
              let cell = pager.cellForItem(at: IndexPath(item: index, section: 0)) else { return nil }
        return Layout(page: cell.convert(cell.bounds, to: window), bar: bar.convert(bar.bounds, to: window),
                      insets: cell.safeAreaInsets)
    }

    /// Where they are once nothing has moved for a while.
    private func settled(on page: HomePage) async throws -> Layout {
        let deadline = ContinuousClock.now + .seconds(10)
        var last: Layout?, still = 0
        while still < 20 {
            guard ContinuousClock.now < deadline else {
                XCTFail("\(page) doesn't come to rest")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
            let now = session.page == page ? layout(of: page) : nil
            still = now != nil && now == last ? still + 1 : 0
            last = now
        }
        return try XCTUnwrap(last)
    }

    // MARK: Launch

    func testThePagesLineUpAtLaunchWithASideInset() async throws {
        for side in Side.allCases {
            for page in HomePage.allCases {
                try await launch(page, side)
                let screen = try XCTUnwrap(window).bounds
                let first = try await settled(on: page)
                XCTAssertEqual(first.page.minX, 0, accuracy: 0.01, "\(page) at launch, inset: \(side)")
                XCTAssertEqual(first.page.width, screen.width, accuracy: 0.01, "\(page) at launch, inset: \(side)")

                // As the tab bar does it.
                let other = page == .camera ? HomePage.chats : .camera
                withAnimation(.snappy) { session.page = other }
                _ = try await settled(on: other)
                withAnimation(.snappy) { session.page = page }
                let back = try await settled(on: page)
                XCTAssertEqual(first, back, "\(page) at launch and after \(other), inset: \(side)")
                try await tearDown()
            }
        }
    }

    /// A review takes the pager away, so the camera page is in a new one afterwards.
    func testTheCameraPageLinesUpAgainAfterAReview() async throws {
        try await launch(.camera, .right)
        let first = try await settled(on: .camera)
        session.draft = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 402, height: 874))
        let deadline = ContinuousClock.now + .seconds(5)
        while layout(of: .camera) != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(layout(of: .camera), "The review is alone on the screen")
        session.discardReview()
        let back = try await settled(on: .camera)
        XCTAssertEqual(back.page.minX, 0, accuracy: 0.01)
        XCTAssertEqual(first, back)
    }

    func testTheTabBarIsWhereItIsAfterASwipe() async throws {
        for side in Side.allCases {
            for page in HomePage.allCases {
                try await launch(page, side)
                let window = try XCTUnwrap(window)
                let first = try await settled(on: page)
                // Below the lists and above the shutter.
                let left = CGPoint(x: 60, y: 480), right = CGPoint(x: 340, y: 480)
                let other = page == .stories ? HomePage.camera : page == .chats ? .camera : .stories
                let onward = page == .stories ? (from: left, to: right) : (from: right, to: left)
                try await Touches.drag([onward], in: window)
                let away = try await settled(on: other)
                XCTAssertEqual(away.page.minX, 0, accuracy: 0.01, "\(other) after a swipe, inset: \(side)")
                try await Touches.drag([(from: onward.to, to: onward.from)], in: window)
                let back = try await settled(on: page)
                XCTAssertEqual(first.bar, away.bar, "\(page) at launch and \(other), inset: \(side)")
                XCTAssertEqual(first.bar, back.bar, "\(page) at launch and after a swipe, inset: \(side)")
                try await tearDown()
            }
        }
    }
}
