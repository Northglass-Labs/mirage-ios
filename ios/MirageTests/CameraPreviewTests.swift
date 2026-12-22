import AVFoundation
import SwiftUI
import XCTest
@testable import Mirage

final class CameraPreviewTests: XCTestCase {
    @MainActor
    func testShutterKeepsTrackingAfterSlidingOutAndSeparatesCancelFromRelease() throws {
        final class Finger: UITouch {
            var position: CGFloat = 520
            override func location(in view: UIView?) -> CGPoint { CGPoint(x: 120, y: position) }
        }
        let finger = Finger()
        let control = CameraShutter.Control()
        let id = UUID()
        var moves: [CGFloat] = []
        var releases: [UUID] = []
        var cancelled: [UUID] = []
        var activated = false
        var shutter = CameraShutter(down: { id }, move: { press, distance in
            XCTAssertEqual(press, id)
            moves.append(distance)
        }, up: { releases.append($0) }, cancel: { cancelled.append($0) },
           activate: { activated = true }, record: {})
        control.install(shutter)
        XCTAssertEqual(control.accessibilityCustomActions?.first?.name, "Start recording")
        XCTAssertTrue(control.beginTracking(finger, with: nil))
        shutter.record = nil
        control.install(shutter)
        XCTAssertNil(control.accessibilityCustomActions)
        for y in [280, 420, 520] {
            finger.position = CGFloat(y)
            XCTAssertTrue(control.continueTracking(finger, with: nil))
        }
        XCTAssertEqual(moves, [240, 100, 0])
        control.endTracking(finger, with: nil)
        XCTAssertTrue(control.beginTracking(finger, with: nil))
        control.cancelTracking(with: nil)
        control.endTracking(finger, with: nil)
        XCTAssertEqual(releases, [id])
        XCTAssertEqual(cancelled, [id])
        XCTAssertTrue(control.accessibilityActivate())
        XCTAssertTrue(activated)
    }

    func testZoomTracksUpwardTravelAndHonorsLensLimit() {
        XCTAssertEqual(RecordingZoom.factor(travel: -160, maximum: 5), 1)
        XCTAssertEqual(RecordingZoom.factor(travel: 4, maximum: 5), 1)
        let halfway = RecordingZoom.factor(travel: 130, maximum: 5)
        XCTAssertGreaterThan(halfway, 1)
        XCTAssertLessThan(halfway, RecordingZoom.factor(travel: 200, maximum: 5))
        XCTAssertEqual(RecordingZoom.factor(travel: 600, maximum: 2.5), 2.5)
        XCTAssertEqual(RecordingZoom.factor(travel: 600, maximum: 120), 6)
        XCTAssertEqual(RecordingZoom.factor(travel: 120, maximum: 1), 1)
    }

    #if DEBUG
    @MainActor
    func testLightingAndZoomDoNotLeakIntoAnotherCapture() async throws {
        let namespace = UUID()
        defer {
            DeviceKey(account: namespace.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
        }
        let camera = Camera()
        camera.synthetic = .capture
        camera.useVideoStorage(in: try Vault(namespace: namespace))
        await camera.start()
        defer { camera.stop() }
        XCTAssertTrue(camera.flashAvailable)
        XCTAssertFalse(camera.flashEnabled)
        camera.toggleFlash()
        XCTAssertTrue(camera.flashEnabled)
        camera.zoomVideo(travel: 140)
        XCTAssertEqual(camera.zoom, 1)
        try await camera.beginVideo(quality: .uhd30, audio: false)
        camera.toggleFlash()
        XCTAssertTrue(camera.flashEnabled)
        camera.zoomVideo(travel: 140)
        XCTAssertGreaterThan(camera.zoom, 1)
        camera.zoomVideo(travel: 0)
        XCTAssertEqual(camera.zoom, 1)
        camera.zoomVideo(travel: 200)
        camera.cancelVideo()
        XCTAssertEqual(camera.zoom, 1)
        await camera.flip()
        XCTAssertFalse(camera.flashAvailable)
        camera.toggleFlash()
        XCTAssertFalse(camera.flashEnabled)
    }
    #endif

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
