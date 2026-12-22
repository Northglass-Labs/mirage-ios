import AVFoundation
import SwiftUI
import XCTest
@testable import Mirage

final class CameraPreviewTests: XCTestCase {
    @MainActor
    func testRemountReusesPreviewWhilePreviousHostIsStillAlive() throws {
        let camera = Camera()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
        func host() -> UIHostingController<CameraSurface> {
            let host = UIHostingController(rootView: CameraSurface(camera: camera))
            host.safeAreaRegions = []
            root.addChild(host)
            host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return host
        }
        func preview(in layer: CALayer) -> AVCaptureVideoPreviewLayer? {
            if let preview = layer as? AVCaptureVideoPreviewLayer { return preview }
            for child in layer.sublayers ?? [] {
                if let match = preview(in: child) { return match }
            }
            return nil
        }
        let first = host()
        let original = try XCTUnwrap(preview(in: first.view.layer))
        let session = try XCTUnwrap(original.session)
        camera.stop()
        let second = host()
        let mounted = try XCTUnwrap(preview(in: second.view.layer))
        XCTAssertTrue(mounted === original)
        XCTAssertTrue(mounted.session === session)
        XCTAssertNil(preview(in: first.view.layer))
        XCTAssertEqual(mounted.videoGravity, .resizeAspectFill)
        XCTAssertEqual(mounted.bounds.size, second.view.bounds.size)
    }
}
