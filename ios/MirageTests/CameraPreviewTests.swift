import AVFoundation
import SwiftUI
import XCTest
@testable import Mirage

final class CameraPreviewTests: XCTestCase {
    private final class Finger: UITouch {
        var position = CGPoint(x: 120, y: 520)
        override func location(in view: UIView?) -> CGPoint { position }
    }

    @MainActor
    func testShutterKeepsTrackingAfterSlidingOutAndSeparatesCancelFromRelease() throws {
        let finger = Finger()
        let control = CameraShutter.Control()
        let id = UUID()
        var moves: [CGSize] = []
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
        for (x, y) in [(120, 280), (120, 420), (48, 500), (150, 540)] {
            finger.position = CGPoint(x: x, y: y)
            XCTAssertTrue(control.continueTracking(finger, with: nil))
        }
        // Left and up are positive.
        XCTAssertEqual(moves, [CGSize(width: 0, height: 240), CGSize(width: 0, height: 100),
                               CGSize(width: 72, height: 20), CGSize(width: -30, height: -20)])
        control.endTracking(finger, with: nil)
        XCTAssertTrue(control.beginTracking(finger, with: nil))
        control.cancelTracking(with: nil)
        control.endTracking(finger, with: nil)
        XCTAssertEqual(releases, [id])
        XCTAssertEqual(cancelled, [id])
        XCTAssertTrue(control.accessibilityActivate())
        XCTAssertTrue(activated)
    }

    // Each drag continues from the last one, and turning back at either end responds at once.
    @MainActor
    func testLockedZoomContinuesAcrossDrags() {
        let control = ZoomSurface.Control()
        var travel: [CGFloat] = []
        control.zoom = { travel.append($0) }
        func drag(_ heights: [CGFloat]) {
            let finger = Finger()
            XCTAssertTrue(control.beginTracking(finger, with: nil))
            for height in heights {
                finger.position.y = 520 - height
                XCTAssertTrue(control.continueTracking(finger, with: nil))
            }
            control.endTracking(finger, with: nil)
        }
        drag([60, 100])
        drag([50])
        drag([-20])
        XCTAssertEqual(travel, [60, 100, 150, 130])
        travel = []
        drag([500, 490])
        XCTAssertEqual(travel, [268, 258])
        travel = []
        drag([-900, -890])
        XCTAssertEqual(travel, [0, 10])
        control.show(zoom: 4, lens: 4)
        travel = []
        drag([5])
        XCTAssertEqual(travel, [5], "A new lens starts over")
        control.show(zoom: 4.2, lens: 4)
        drag([5])
        control.show(zoom: 4, lens: 4)
        drag([5])
        XCTAssertEqual(travel, [5, 10, 5], "So does the chosen one after a drag")
        XCTAssertEqual(RecordingZoom.factor(travel: 268, maximum: 6), 6)
        XCTAssertFalse(control.gestureRecognizerShouldBegin(UIPanGestureRecognizer()), "A swipe would leave the camera")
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

    // Factors as each kind of iPhone reports them. The widest lens is always 1 to the device.
    func testLensesAreNamedByTheZoomPeopleKnow() {
        func lenses(_ multiplier: CGFloat, _ switchOvers: [CGFloat], native: [CGFloat] = [], maximum: CGFloat = 100) -> [CGFloat] {
            LensZoom(multiplier: multiplier, switchOvers: switchOvers, native: native, maximum: maximum).factors
        }
        XCTAssertEqual(lenses(0.5, [2, 8], native: [4, 16]), [0.5, 1, 2, 4], "Wide, ultra wide and a 4× lens")
        XCTAssertEqual(lenses(0.5, [2, 10], native: [4]), [0.5, 1, 2, 5])
        XCTAssertEqual(lenses(0.5, [2, 6]), [0.5, 1, 3])
        XCTAssertEqual(lenses(0.5, [2]), [0.5, 1])
        XCTAssertEqual(lenses(1, [2], native: [2]), [1, 2], "A lens isn't offered twice")
        XCTAssertEqual(lenses(1, [], native: [2]), [1, 2])
        XCTAssertEqual(lenses(1, []), [], "Nothing to choose")
        XCTAssertEqual(lenses(0.5, [2, 8], maximum: 6), [0.5, 1])
        XCTAssertEqual([0.5, 1, 4, 12.34].map(LensZoom.text), ["0.5×", "1×", "4×", "12.3×"])
    }

    #if DEBUG
    @MainActor
    func testAChosenLensStaysForTheNextCaptureAndSlidesZoomFromIt() async throws {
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
        XCTAssertEqual(camera.lenses, [0.5, 1, 2, 4])
        camera.choose(lens: 3)
        XCTAssertEqual(camera.lens, 1, "There is no such lens")
        camera.choose(lens: 0.5)
        XCTAssertEqual(camera.zoom, 0.5)
        try await camera.beginVideo(audio: false)
        camera.zoomVideo(travel: 0)
        XCTAssertEqual(camera.zoom, 0.5)
        camera.zoomVideo(travel: 268)
        XCTAssertEqual(camera.zoom, 3)
        camera.choose(lens: 2)
        XCTAssertEqual(camera.zoom, 2, "Another lens during a recording")
        camera.zoomVideo(travel: 268)
        XCTAssertEqual(camera.zoom, 6, "The synthetic lens limit")
        camera.cancelVideo()
        XCTAssertEqual(camera.zoom, 2)
        await camera.start()
        XCTAssertEqual(camera.lens, 2)
        await camera.flip()
        XCTAssertEqual(camera.lenses, [])
        XCTAssertEqual(camera.zoom, 1)
        await camera.flip()
        XCTAssertEqual(camera.lens, 1)
    }

    @MainActor
    func testAPinchLeavesTheLensUntilItsReadoutIsTapped() async throws {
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
        camera.choose(lens: 2)
        XCTAssertNil(camera.pinched)
        camera.pinch(to: 1.7)
        XCTAssertEqual(camera.zoom, 1.7)
        XCTAssertEqual(camera.pinched, 1.7)
        XCTAssertEqual(camera.lens, 2)
        camera.pinch(to: 0.1)
        XCTAssertEqual(camera.zoom, 0.5, "No wider than the widest lens")
        camera.pinch(to: 500)
        XCTAssertEqual(camera.zoom, 12)
        camera.pinch(to: .nan)
        XCTAssertEqual(camera.zoom, 12)
        camera.endPinch()
        XCTAssertEqual(camera.zoom, 2, "Back to the lens from before")
        XCTAssertNil(camera.pinched)

        camera.pinch(to: 3)
        camera.pinch(to: 2)
        XCTAssertNil(camera.pinched, "Exactly at the lens its button is back")
        camera.pinch(to: 1.5)
        try await camera.beginVideo(audio: false)
        XCTAssertEqual(camera.zoom, 1.5)
        camera.zoomVideo(travel: 268)
        XCTAssertEqual(camera.zoom, 6)
        camera.pinch(to: 4)
        XCTAssertEqual(camera.zoom, 6, "A recording zooms by sliding")
        camera.cancelVideo()
        XCTAssertEqual(camera.zoom, 1.5, "A recording goes back to where it began")
        camera.choose(lens: 1)
        XCTAssertNil(camera.pinched)
        camera.pinch(to: 3)
        await camera.flip()
        XCTAssertNil(camera.pinched)
        XCTAssertEqual(camera.zoom, 1)
        camera.pinch(to: 2.5)
        XCTAssertEqual(camera.zoom, 2.5, "The front camera has one lens and zooms too")
    }

    func testAPinchReachesThreeTimesTheLongestLens() {
        let triple = LensZoom(multiplier: 0.5, switchOvers: [2, 8], native: [4], maximum: 100)
        XCTAssertEqual(triple.range(minimum: 1, maximum: 100), 0.5...12)
        XCTAssertEqual(triple.range(minimum: 1, maximum: 10), 0.5...5, "No further than the device goes")
        XCTAssertEqual(LensZoom.single.range(minimum: 1, maximum: 16), 1...6)
        XCTAssertEqual(LensZoom.single.range(minimum: 1, maximum: 1), 1...1)
    }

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
        try await camera.beginVideo(audio: false)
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
