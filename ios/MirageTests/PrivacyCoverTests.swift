import UIKit
import XCTest
@testable import Mirage

/// What stands over Mirage while it isn't in focus. It looks like the launch screen.
@MainActor
final class PrivacyCoverTests: XCTestCase {
    private var window: UIWindow?
    private var cover: PrivacyCover?

    override func tearDown() async throws {
        // It lifts its shields a moment later, and one of them is over the window that gets every touch first.
        cover?.reveal()
        await withCheckedContinuation { lifted in DispatchQueue.main.async { lifted.resume() } }
        cover = nil
        window?.isHidden = true
        window = nil
    }

    private func coveredWindow() throws -> (window: UIWindow, shield: UIView) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), cover = PrivacyCover()
        window.rootViewController = UIViewController()
        window.isHidden = false
        self.window = window
        self.cover = cover
        cover.cover()
        let shield = try XCTUnwrap(window.subviews.last)
        XCTAssertFalse(shield === window.rootViewController?.view)
        window.layoutIfNeeded()
        return (window, shield)
    }

    func testTheCoverShowsTheLogoInItsMiddle() throws {
        let (window, shield) = try coveredWindow()
        XCTAssertEqual(shield.frame, window.bounds)
        XCTAssertEqual(shield.subviews.count, 1)
        let logo = try XCTUnwrap(shield.subviews.first as? UIImageView)
        XCTAssertEqual(logo.image, try XCTUnwrap(UIImage(named: "Logo")))
        XCTAssertEqual(logo.frame.size, CGSize(width: 128, height: 128))
        // The middle of the screen can lie between two pixels, and the logo starts on one of them.
        let halfPixel = 0.5 / window.screen.scale + 0.001
        XCTAssertEqual(logo.frame.midX, window.bounds.midX, accuracy: halfPixel)
        XCTAssertEqual(logo.frame.midY, window.bounds.midY, accuracy: halfPixel)
        // It stays there when the window changes.
        window.frame.size = CGSize(width: 700, height: 500)
        window.layoutIfNeeded()
        XCTAssertEqual(logo.frame, CGRect(x: 286, y: 186, width: 128, height: 128))
    }

    func testTheCoverHasTheColorOfTheLaunchScreen() throws {
        let (_, shield) = try coveredWindow(), launch = try XCTUnwrap(UIColor(named: "Launch"))
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            XCTAssertEqual(shield.backgroundColor?.resolvedColor(with: traits), launch.resolvedColor(with: traits))
        }
        let screen = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
        XCTAssertEqual(screen["UIColorName"] as? String, "Launch")
        XCTAssertEqual(screen["UIImageName"] as? String, "Logo")
    }

    func testVoiceOverFindsNothingUnderOrOnTheCover() throws {
        let (_, shield) = try coveredWindow()
        XCTAssertTrue(shield.accessibilityViewIsModal)
        XCTAssertFalse(shield.isAccessibilityElement)
        let logo = try XCTUnwrap(shield.subviews.first)
        XCTAssertFalse(logo.isAccessibilityElement)
        XCTAssertNil(logo.accessibilityLabel)
    }
}
