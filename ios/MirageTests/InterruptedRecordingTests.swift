@preconcurrency import AVFoundation
import SwiftUI
import XCTest
@testable import Mirage

/// Drives the real capture screen, shutter and privacy cover. Only the camera is generated.
@MainActor
final class InterruptedRecordingTests: XCTestCase {
    private var namespace = UUID()
    private let center = NotificationCenter.default
    private var window: UIWindow?
    private var session: Session!
    private var cover: PrivacyCover?

    override func tearDown() async throws {
        session?.leave()
        cover?.reveal()
        window?.isHidden = true
        window = nil
        cover = nil
        session = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    /// The last refresh of a closed session can still write to its folder, so the next one gets its own.
    private func close() async throws {
        try await tearDown()
        namespace = UUID()
    }

    // MARK: Stage

    private func open(_ scenario: SyntheticScenario = .capture) async throws {
        session = try await scenario.session(namespace: namespace)
        cover = PrivacyCover()
        cover?.session = session
        session.setActive(true)
        await session.refresh()
        try show(HomeView())
    }

    private func openReply(_ scenario: SyntheticScenario = .capture, to thread: (Session) throws -> ConversationID) async throws {
        session = try await scenario.session(namespace: namespace)
        cover = PrivacyCover()
        cover?.session = session
        session.active = true // Without a sync, which could change a group.
        await session.refresh()
        let thread = try thread(session)
        if case .group = thread {
            _ = try await session.groups.refreshGroups()
            await session.refresh()
        }
        session.path = [.conversation(thread)]
        await session.refresh()
        session.capture(for: thread)
        await session.refresh()
        try show(CaptureView(thread: thread))
    }

    private func show(_ view: some View) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view.environment(session!))
        window.isHidden = false
        self.window = window
    }

    private func wait(_ reason: String, seconds: Int = 10, file: StaticString = #filePath, line: UInt = #line,
                      until done: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func find<T: UIView>(_ type: T.Type, in view: UIView? = nil) -> T? {
        guard let view = view ?? window else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private var scratch: [String] {
        get throws { try FileManager.default.contentsOfDirectory(atPath: session.pairing.vault.videoFiles.scratch.path) }
    }

    private var recording: Bool { UIApplication.shared.isIdleTimerDisabled }
    private var covered: Bool { window?.subviews.last?.accessibilityViewIsModal == true }

    private enum Grip: CaseIterable { case held, locked, lockedEarly, touchLostFirst, touchLostAfter, lifted }

    /// Starts a recording. Returns what iOS does to the finger once the app is inactive.
    private func record(_ grip: Grip) async throws -> () -> Void {
        try await wait("camera") { session.camera.state == .ready && find(CameraShutter.Control.self)?.actions?.record != nil }
        let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
        let id = try XCTUnwrap(shutter.actions?.down())
        if grip == .lockedEarly { shutter.actions?.move(id, CGSize(width: 80, height: 4)) }
        try await wait("the first frame") { recording && session.camera.recorded }
        // Let the screen catch up.
        try await wait("a new shutter") { find(CameraShutter.Control.self)?.accessibilityCustomActions == nil }
        switch grip {
        case .held: return {}
        case .locked:
            shutter.actions?.move(id, CGSize(width: 40, height: 4))
            shutter.actions?.move(id, CGSize(width: 80, height: 4))
            shutter.actions?.up(id)
        case .lockedEarly: shutter.actions?.up(id)
        case .touchLostFirst: shutter.actions?.cancel(id)
        case .touchLostAfter: return { shutter.actions?.cancel(id) }
        case .lifted: shutter.actions?.up(id)
        }
        return {}
    }

    private func resign() { center.post(name: UIApplication.willResignActiveNotification, object: nil) }
    private func activate() { center.post(name: UIApplication.didBecomeActiveNotification, object: nil) }

    /// Comes back and stays. The clip opens a moment later.
    private func comeBack(file: StaticString = #filePath, line: UInt = #line) async throws -> VideoReview {
        activate()
        try await wait("review", file: file, line: line) { session.videoReview != nil }
        return try XCTUnwrap(session.videoReview)
    }

    /// The user ended the recording.
    private func reviewed() async throws -> VideoReview {
        try await wait("review") { session.videoReview?.playing == true }
        return try XCTUnwrap(session.videoReview)
    }

    private func holdShutter() async throws {
        try await wait("camera") { session.camera.state == .ready && find(CameraShutter.Control.self)?.actions?.record != nil }
        _ = try XCTUnwrap(find(CameraShutter.Control.self)?.actions?.down())
        let deadline = ContinuousClock.now + .seconds(10)
        while !recording, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(recording)
    }

    /// The app is active, so nothing covers the screen. The clip still waits with the camera off.
    private func checkHeld(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(session.kept, file: file, line: line)
        XCTAssertNil(session.review, file: file, line: line)
        XCTAssertFalse(session.cameraIdle, file: file, line: line)
        XCTAssertFalse(recording, file: file, line: line)
        XCTAssertEqual(session.camera.state, .starting, "The lens is off", file: file, line: line)
    }

    private func written() async throws { try await wait("the clip") { session.kept?.result != nil } }

    private func checkHidden(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(covered, file: file, line: line)
        XCTAssertNil(session.review, file: file, line: line)
        XCTAssertFalse(session.canReviewPhoto, file: file, line: line)
        XCTAssertFalse(recording, file: file, line: line)
        XCTAssertEqual(session.camera.state, .starting, "The lens is off", file: file, line: line)
        XCTAssertNil(find(VideoSurface.Surface.self), file: file, line: line)
    }

    private func checkDiscarded(file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertNil(session.kept, file: file, line: line)
        XCTAssertNil(session.review, file: file, line: line)
        try await wait("no clear video", file: file, line: line) { try scratch.isEmpty }
        try await Task.sleep(for: .milliseconds(100)) // The screen notices that the app is inactive.
        activate()
        try await wait("camera", file: file, line: line) { session.camera.state == .ready }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(session.review, file: file, line: line)
        XCTAssertTrue(session.cameraIdle, file: file, line: line)
        XCTAssertEqual(try scratch, [], file: file, line: line)
    }

    // MARK: Pages

    /// The picture lies behind the pager, so anything a page leaves behind would hide it.
    func testTheCameraShowsAgainAfterEveryOtherPage() async throws {
        try await open()
        session.page = .camera
        let window = try XCTUnwrap(window)
        func picture() -> [UInt8] {
            let size = CGSize(width: 40, height: 80), format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            // The middle of the screen, away from the controls.
            var pixels = [UInt8](repeating: 0, count: 20 * 20 * 4)
            let context = CGContext(data: &pixels, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image.cgImage!.cropping(to: CGRect(x: 10, y: 25, width: 20, height: 20))!,
                          in: CGRect(x: 0, y: 0, width: 20, height: 20))
            return pixels
        }
        func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
            zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
        }
        try await Task.sleep(for: .seconds(1))
        let camera = picture()
        for page in [HomePage.chats, .stories] {
            withAnimation(.snappy) { session.page = page }
            try await Task.sleep(for: .seconds(1))
            XCTAssertGreaterThan(difference(picture(), camera), 20, "\(page) covers the camera")
            withAnimation(.snappy) { session.page = .camera }
            try await Task.sleep(for: .seconds(1))
            XCTAssertLessThan(difference(picture(), camera), 5, "The camera is back after \(page)")
        }
    }

    // MARK: Two quick taps

    private func shutterFrame() throws -> CGRect {
        let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
        return shutter.convert(shutter.bounds, to: window)
    }

    private let picture = CGPoint(x: 200, y: 300)

    func testTwoTapsOnThePictureFlipTheCamera() async throws {
        try await open()
        let camera = session.camera, window = try XCTUnwrap(window)
        for front in [true, false] {
            try await wait("camera") { camera.state == .ready }
            try await Touches.tap(picture, in: window)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(camera.front, !front, "One tap does nothing")
            try await Touches.tap(picture, times: 2, in: window)
            try await wait("the other camera", seconds: 2) { camera.front == front }
        }
        try await wait("camera") { camera.state == .ready }
        try await Touches.tap(picture, times: 3, in: window)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(camera.front, "One more tap doesn't flip it back")
        XCTAssertNil(session.review)
    }

    func testControlsAndOtherGesturesKeepTheirTouches() async throws {
        try await open()
        let camera = session.camera, window = try XCTUnwrap(window)
        try await wait("camera") { camera.state == .ready }
        try await Task.sleep(for: .milliseconds(300))
        let shutter = try shutterFrame()

        // The third of four lenses, above the shutter.
        try await Touches.tap(CGPoint(x: shutter.midX + 24, y: shutter.minY - 36), times: 2, in: window)
        try await wait("the lens", seconds: 2) { camera.lens == 2 }
        try await Touches.tap(CGPoint(x: 56, y: shutter.midY), in: window)
        try await wait("the flash", seconds: 2) { camera.flashEnabled }
        try await Touches.tap(CGPoint(x: 56, y: shutter.midY), times: 2, in: window)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(camera.flashEnabled, "Off and on again")

        try await Touches.drag([(CGPoint(x: 190, y: 320), CGPoint(x: 120, y: 220)),
                                (CGPoint(x: 210, y: 340), CGPoint(x: 280, y: 440))], in: window)
        try await wait("the pinch", seconds: 2) { camera.zoom > 2 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(camera.front)

        try await Touches.tap(CGPoint(x: shutter.midX, y: shutter.midY), times: 2, in: window)
        try await wait("the photo") { session.draft != nil }
        XCTAssertFalse(camera.front)
        session.discardReview()
        try await wait("camera") { camera.state == .ready }
        XCTAssertFalse(camera.front)

        try await Touches.drag([(CGPoint(x: 330, y: 300), CGPoint(x: 40, y: 300))], in: window)
        try await wait("the next page", seconds: 3) { session.page != .camera }
        XCTAssertFalse(camera.front)
    }

    func testNothingFlipsDuringALockedRecording() async throws {
        try await open()
        _ = try await record(.locked)
        let window = try XCTUnwrap(window)
        try await wait("the zoom") { find(ZoomSurface.Control.self) != nil }
        // Touches do arrive there.
        try await Touches.drag([(CGPoint(x: 200, y: 450), picture)], in: window)
        try await wait("the drag", seconds: 2) { session.camera.zoom > 1 }
        try await Touches.tap(picture, times: 2, in: window)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(session.camera.front)
        XCTAssertTrue(recording)
        session.camera.cancelVideo()
    }

    // MARK: Interrupted while nothing is recorded

    func testAnIdleCameraThatIsInterruptedSaysSoAndComesBackByItself() async throws {
        try await open()
        let camera = session.camera
        try await wait("camera") { camera.state == .ready }
        center.post(name: AVCaptureSession.wasInterruptedNotification, object: camera.captureSession, userInfo: [
            AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(camera.state, .ready, "A call takes only the microphone")
        depart(.lostCamera)
        try await wait("the notice", seconds: 3) { camera.state == .unavailable }
        XCTAssertNil(session.alert)
        center.post(name: AVCaptureSession.interruptionEndedNotification, object: camera.captureSession)
        try await wait("the camera again", seconds: 3) { camera.state == .ready }
    }

    func testAnIdleCameraStartsAgainAfterTheSystemsMediaServicesDid() async throws {
        try await open()
        let camera = session.camera
        try await wait("camera") { camera.state == .ready }
        let before = camera.generation
        center.post(name: AVCaptureSession.runtimeErrorNotification, object: camera.captureSession, userInfo: [
            AVCaptureSessionErrorKey: AVError(.mediaServicesWereReset)])
        try await wait("a new start", seconds: 3) { camera.generation != before && camera.state == .ready }
        XCTAssertNil(session.alert)
    }

    /// What arrives late belongs to the camera from before.
    func testAnInterruptionFromBeforeLeavingDoesNotCountAfterIt() async throws {
        try await open()
        let camera = session.camera
        try await wait("camera") { camera.state == .ready }
        depart(.lostCamera)
        resign()
        activate()
        try await wait("the camera again", seconds: 3) { camera.state == .ready }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(camera.state, .ready)
    }

    // MARK: Inactive and back

    func testInactiveEndsTheRecordingOnceAndKeepsItForTheReturn() async throws {
        try await open()
        for grip in Grip.allCases {
            let loseTouch = try await record(grip)
            resign()
            XCTAssertNotNil(session.kept, "\(grip)")
            loseTouch()
            checkHidden()
            try await written()
            checkHidden()
            XCTAssertEqual(try scratch.count, 1, "\(grip)")
            try await Task.sleep(for: .milliseconds(100))
            checkHidden()

            let review = try await comeBack()
            XCTAssertNil(session.kept)
            XCTAssertNil(session.alert)
            XCTAssertTrue(FileManager.default.fileExists(atPath: review.draft.url.path))
            try await wait("the uncovered preview") { !covered && review.playing }
            XCTAssertEqual(try scratch, [review.draft.url.lastPathComponent])
            session.discardReview()
            try await wait("camera") { session.camera.state == .ready }
            XCTAssertNil(session.review, "\(grip) finished twice")
            XCTAssertEqual(try scratch, [])
        }
    }

    func testReturningBeforeTheClipIsWrittenStillOpensIt() async throws {
        try await open()
        _ = try await record(.locked)
        resign()
        activate()
        XCTAssertNotNil(session.kept)
        XCTAssertNil(session.review)
        XCTAssertFalse(session.cameraIdle)
        // Going inactive again must not touch the clip that is still being written.
        resign()
        activate()
        XCTAssertNotNil(session.kept)
        try await wait("review") {
            XCTAssertTrue(session.review != nil || session.camera.state == .starting, "The camera cannot restart over the clip")
            return session.review != nil
        }
        XCTAssertNil(session.kept)
        try await wait("the preview") { session.videoReview?.playing == true }
    }

    // Notification Center makes the app active for an instant while it is pulled down. The clip must
    // neither appear then nor be lost when the app becomes inactive again.
    func testBecomingActiveForAnInstantIsNotAReturn() async throws {
        try await open()
        session.settleTime = .milliseconds(50)
        _ = try await record(.locked)
        resign()
        try await written()
        // Nothing runs between these two, so only cancelling keeps the timer from finishing.
        activate()
        resign()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.kept?.settled, false)
        for pause in [0, 100] {
            session.settleTime = .seconds(60)
            activate()
            try await Task.sleep(for: .milliseconds(pause))
            XCTAssertNil(session.review)
            resign()
            session.settleTime = .milliseconds(50)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNotNil(session.kept)
            checkHidden()
        }
        let review = try await comeBack()
        XCTAssertEqual(try scratch, [review.draft.url.lastPathComponent])

        // Leaving from there still discards it.
        session.discardReview()
        _ = try await record(.held)
        resign()
        try await written()
        activate()
        resign()
        depart(.background)
        try await checkDiscarded()
    }

    func testLeavingTheCameraWhileTheClipIsWrittenDiscardsIt() async throws {
        try await open(.videoLimit)
        _ = try await record(.locked)
        resign()
        activate()
        XCTAssertNotNil(session.kept)
        session.page = .chats
        XCTAssertNil(session.kept)
        try await wait("no clear video") { try scratch.isEmpty }
        try await Task.sleep(for: .milliseconds(100)) // The screen notices that the camera is gone.
        session.page = .camera
        try await wait("camera") { session.camera.state == .ready }
        XCTAssertNil(session.review)
    }

    // MARK: Review

    /// Something is on top of the app. The review stays, but nobody can see, hear or send it.
    private func checkReviewWaits(_ review: VideoReview, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(covered, file: file, line: line)
        XCTAssertTrue(session.videoReview === review, file: file, line: line)
        XCTAssertFalse(session.canReviewPhoto, file: file, line: line)
        XCTAssertFalse(review.playing, file: file, line: line)
        XCTAssertNil(review.layer.player, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: review.draft.url.path), file: file, line: line)
    }

    func testVideoReviewSurvivesInactivityAndIsDiscardedOnLeaving() async throws {
        try await open()
        for departure in [Departure.background, .phoneLock, .forceQuit, .sceneGone] {
            let kept = departure == .background // A clip kept by an earlier interruption is an ordinary review.
            _ = try await record(kept ? .held : .lifted)
            if kept { resign() }
            let review = kept ? try await comeBack() : try await reviewed()
            review.toggleMute()
            review.playback = .once
            session.captionDraft.start()
            session.captionDraft.type("Half a wo")
            let text = session.captionDraft
            for _ in 0..<2 {
                resign()
                checkReviewWaits(review)
                try await Task.sleep(for: .milliseconds(100))
                checkReviewWaits(review)
                activate()
                try await wait("the preview again") { review.playing && !covered }
                XCTAssertTrue(session.videoReview === review)
                XCTAssertTrue(review.muted)
                XCTAssertEqual(review.playback, .once)
                XCTAssertEqual(session.captionDraft, text)
                try await wait("the text field again") { find(CaptionField.Field.self)?.text == "Half a wo" }
            }
            resign()
            depart(departure)
            XCTAssertNil(session.review, "\(departure)")
            XCTAssertEqual(session.captionDraft, CaptionDraft(), "\(departure)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: review.draft.url.path), "\(departure)")
            try await checkDiscarded()
        }
    }

    func testReturningAtOnceStillPlaysTheReview() async throws {
        try await open()
        _ = try await record(.lifted)
        let review = try await reviewed()
        resign()
        activate()
        try await wait("the preview") { review.playing }
        XCTAssertTrue(session.videoReview === review)
    }

    // Notification Center makes the app active for an instant here too.
    func testReviewPlaysAgainOnlyOnceTheAppStaysActive() async throws {
        try await open()
        session.settleTime = .seconds(60)
        _ = try await record(.lifted)
        let review = try await reviewed() // An ordinary review doesn't wait.
        resign()
        try await Task.sleep(for: .milliseconds(100))
        activate()
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(5))
            XCTAssertFalse(review.playing)
            XCTAssertNil(review.layer.player)
        }
        resign()
        session.settleTime = .milliseconds(300)
        try await Task.sleep(for: .milliseconds(100))
        checkReviewWaits(review)
        let start = ContinuousClock.now
        activate()
        try await wait("the preview") { review.playing && !covered }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(300))
        XCTAssertTrue(session.videoReview === review)
    }

    func testCallThatOnlyMakesTheAppInactiveKeepsTheReview() async throws {
        try await open()
        _ = try await record(.lifted)
        let review = try await reviewed()
        session.camera.callInProgress = { true }
        depart(.call)
        interruptSound(.began)
        resign()
        checkReviewWaits(review)
        session.camera.callInProgress = { false }
        activate()
        try await wait("the preview") { review.playing }
        XCTAssertTrue(session.videoReview === review)
    }

    func testPhotoReviewSurvivesInactivityAndIsDiscardedOnLeaving() async throws {
        try await openReply(.groupLake) { .group(try XCTUnwrap($0.inbox.groups.first).id) }
        let audience = try XCTUnwrap(session.photoReview).roster
        let photo = try await Draft.prepare(SyntheticScenario.jpeg(), framing: CGSize(width: 390, height: 844))
        session.draft = photo
        session.captionDraft.start()
        session.captionDraft.type("Half a wo")
        let text = session.captionDraft
        resign()
        XCTAssertTrue(covered)
        XCTAssertEqual(session.draft?.photo.digest, photo.photo.digest)
        XCTAssertFalse(session.canReviewPhoto)
        // A refresh that is still running must not take the inactive review for a lost membership.
        await session.refresh()
        activate()
        try await wait("the group") { session.canReviewPhoto }
        XCTAssertEqual(session.draft?.photo.digest, photo.photo.digest)
        XCTAssertEqual(session.photoReview?.roster, audience)
        XCTAssertNil(session.alert)
        XCTAssertEqual(session.captionDraft, text)
        resign()
        depart(.background)
        XCTAssertNil(session.review)
        XCTAssertEqual(session.captionDraft, CaptionDraft())
        activate()
        await session.refresh()
        XCTAssertNil(session.review)
        XCTAssertNil(session.photoReview)
    }

    func testReviewedReplyIsCheckedAgainOnReturn() async throws {
        for changed in [false, true] {
            try await openReply { .direct(try XCTUnwrap($0.inbox.friends.first).id) }
            let peer = try XCTUnwrap(session.inbox.friends.first)
            _ = try await record(.lifted)
            let review = try await reviewed()
            resign()
            checkReviewWaits(review)
            if changed { try await session.pairing.vault.transaction { $0.suspend(peer.id) } }
            activate()
            await session.refresh()
            if changed {
                XCTAssertNil(session.review)
                try await wait("no clear video") { try scratch.isEmpty }
            } else {
                XCTAssertTrue(session.videoReview === review)
                XCTAssertTrue(review.hasAccess)
                await session.sendVideo(playback: .once, retention: .saved, to: .direct(peer.id), audience: nil,
                                        policy: peer.policy)
                XCTAssertNil(session.review)
                let sent = try await session.pairing.vault.inspect { state, _ in state.history.values.map(\.conversation) }
                XCTAssertEqual(sent, [.direct(peer.id)])
            }
            try await close()
        }
    }

    func testReviewChecksSupportAgainWhenTextIsAddedOrCleared() async throws {
        try await openReply(.videoBuild6) { .direct(try XCTUnwrap($0.inbox.friends.first).id) }
        let clip = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .uhd30, audio: true)
        try await wait("camera") { session.camera.state == .ready }
        session.finishCapture(clip, generation: session.camera.generation)
        let review = try await reviewed()
        XCTAssertNil(review.capabilityError)
        session.captionDraft.type("Hello")
        try await wait("the update prompt") { review.capabilityError == .updateRequired }
        // The prompt can cover text that was already placed.
        try await wait("the prompt on screen") { find(CaptionSurface.Surface.self)?.notices.isEmpty == false }
        try await Task.sleep(for: .milliseconds(300))
        let surface = try XCTUnwrap(find(CaptionSurface.Surface.self))
        let prompt = try XCTUnwrap(surface.notices.max { $0.width < $1.width })
        let middle = CGPoint(x: prompt.midX, y: prompt.midY)
        XCTAssertTrue(window?.hitTest(middle, with: nil) === surface, "A drag there moves the text")
        XCTAssertFalse(surface.types(at: middle), "A tap there does not type")
        XCTAssertFalse(window?.hitTest(CGPoint(x: prompt.maxX - 30, y: prompt.midY), with: nil) === surface, "Check again")
        checkTouchesPass(prompt, to: surface)
        session.captionDraft.type("")
        session.captionDraft.finish()
        try await wait("no prompt") { review.capabilityError == nil }
    }

    // On iOS 18, text, symbols and shapes take touches that nothing asked for.
    func testAPlainNoticeLetsTouchesThrough() async throws {
        try await open()
        _ = try await record(.locked)
        interruptSound(.began)
        let review = try await reviewed()
        XCTAssertTrue(review.soundLost)
        session.captionDraft.type("Hello")
        session.captionDraft.finish()
        try await wait("the notice") { find(CaptionSurface.Surface.self)?.notices.isEmpty == false }
        try await Task.sleep(for: .milliseconds(300))
        let surface = try XCTUnwrap(find(CaptionSurface.Surface.self))
        XCTAssertEqual(surface.notices.count, 1)
        checkTouchesPass(try XCTUnwrap(surface.notices.first), to: surface)
    }

    /// A drag that starts on a notice moves the text. A tap there does nothing.
    private func checkTouchesPass(_ notice: CGRect, to surface: CaptionSurface.Surface, line: UInt = #line) {
        for (part, point) in [("text", CGPoint(x: notice.midX, y: notice.midY)), ("start", CGPoint(x: notice.minX + 24, y: notice.midY)),
                              ("background", CGPoint(x: notice.midX, y: notice.minY + 3)),
                              ("border", CGPoint(x: notice.midX, y: notice.minY + 0.5))] {
            XCTAssertTrue(window?.hitTest(point, with: nil) === surface, part, line: line)
            XCTAssertFalse(surface.types(at: point), part, line: line)
        }
    }

    func testBecomingInactiveStopsASendThatIsNotQueuedYet() async throws {
        try await openReply { .direct(try XCTUnwrap($0.inbox.friends.first).id) }
        let peer = try XCTUnwrap(session.inbox.friends.first)
        _ = try await record(.lifted)
        let review = try await reviewed()
        func send() async {
            await session.sendVideo(playback: .once, retention: .saved, to: .direct(peer.id), audience: nil, policy: peer.policy)
        }
        func queued() async throws -> Int {
            try await session.pairing.vault.inspect { state, _ in state.videoOutbox.count }
        }
        for returning in [false, true] {
            let sending = Task { await send() }
            try await wait("the send") { review.submission != nil }
            resign()
            if returning { activate() }
            await sending.value
            let count = try await queued()
            XCTAssertEqual(count, 0)
            XCTAssertTrue(session.videoReview === review)
            XCTAssertNil(session.alert)
            if !returning {
                checkReviewWaits(review)
                activate()
            }
            await session.refresh()
            try await wait("the preview") { review.playing }
        }
        await send()
        let count = try await queued()
        XCTAssertEqual(count, 1)
        XCTAssertNil(session.review)
    }

    func testNothingIsKeptBeforeRecordingStarts() async throws {
        try await open()
        try await wait("camera") { session.camera.state == .ready && find(CameraShutter.Control.self)?.actions?.record != nil }
        _ = try XCTUnwrap(find(CameraShutter.Control.self)?.actions?.down())
        XCTAssertNotNil(session.captureID)
        resign()
        XCTAssertNil(session.kept)
        checkHidden()
        try await checkDiscarded()
    }

    // Holding the shutter turns the camera to video, but no frame has been written yet.
    func testNothingIsKeptBeforeTheFirstFrame() async throws {
        try await open()
        for microphone in [false, true] {
            try await holdShutter()
            if microphone {
                interruptSound(.began)
                try await wait("the end") { !recording }
                XCTAssertEqual(session.alert, VideoCaptureError.interrupted.localizedDescription)
                session.alert = nil
            }
            resign()
            XCTAssertNil(session.kept)
            checkHidden()
            try await checkDiscarded()
            XCTAssertNil(session.alert)
        }
    }

    // MARK: Leaving

    private enum Departure: CaseIterable { case background, phoneLock, call, callTakingMicrophone, lostCamera, forceQuit, sceneGone }

    private func depart(_ departure: Departure) {
        switch departure {
        case .background: center.post(name: UIScene.didEnterBackgroundNotification, object: nil)
        case .phoneLock: center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        case .forceQuit: center.post(name: UIApplication.willTerminateNotification, object: nil)
        case .sceneGone: center.post(name: UIScene.didDisconnectNotification, object: nil)
        case .call: center.post(name: CallMonitor.began, object: nil)
        case .callTakingMicrophone:
            session.camera.callInProgress = { true }
            interruptSound(.began)
        case .lostCamera:
            center.post(name: AVCaptureSession.wasInterruptedNotification, object: session.camera.captureSession, userInfo: [
                AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.videoDeviceInUseByAnotherClient.rawValue])
        }
    }

    private func interruptSound(_ type: AVAudioSession.InterruptionType) {
        center.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    func testLeavingAfterTheClipIsWrittenDiscardsIt() async throws {
        try await open()
        for departure in Departure.allCases {
            _ = try await record(departure == .background ? .held : .locked)
            resign()
            try await written()
            XCTAssertEqual(try scratch.count, 1)
            depart(departure)
            try await wait("\(departure)") { session.kept == nil }
            XCTAssertTrue(covered)
            session.camera.callInProgress = { false }
            try await checkDiscarded()
        }
    }

    func testLeavingBeforeTheClipIsWrittenDiscardsIt() async throws {
        // This clip takes many seconds to write.
        try await open(.videoLimit)
        for departure in Departure.allCases {
            _ = try await record(departure == .background ? .locked : .held)
            try await wait("the file") { try !scratch.isEmpty }
            resign()
            XCTAssertNotNil(session.kept)
            XCTAssertNil(session.kept?.result)
            XCTAssertFalse(try scratch.isEmpty)
            depart(departure)
            try await wait("\(departure)") { session.kept == nil }
            XCTAssertTrue(covered)
            session.camera.callInProgress = { false }
            try await checkDiscarded()
        }
    }

    // These can also arrive first, or without the app ever becoming inactive.
    func testLeavingWhileRecordingDiscardsIt() async throws {
        try await open()
        for departure in Departure.allCases where departure != .call {
            _ = try await record(.locked)
            depart(departure)
            try await wait("\(departure)") { !recording }
            resign()
            XCTAssertNil(session.kept)
            session.camera.callInProgress = { false }
            session.alert = nil
            try await checkDiscarded()
        }
    }

    // A call can be announced before the app becomes inactive. One that was only silenced and is
    // over by then takes nothing away.
    func testCallThatStartedWhileRecordingDecidesWhenTheAppBecomesInactive() async throws {
        try await open()
        for ongoing in [true, false] {
            _ = try await record(.locked)
            session.camera.callInProgress = { true }
            depart(.call)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(recording, "The call has not interrupted anything yet")
            session.camera.callInProgress = { ongoing }
            resign()
            XCTAssertEqual(session.kept == nil, ongoing)
            if ongoing {
                session.camera.callInProgress = { false }
                try await checkDiscarded()
            } else {
                try await written()
                _ = try await comeBack()
                session.discardReview()
            }
        }
    }

    func testTouchLostWhileAPhoneRingsIsDecidedByWhatHappensNext() async throws {
        try await open()
        for inactive in [false, true] {
            session.settleTime = inactive ? .seconds(60) : .milliseconds(50)
            let loseTouch = try await record(.touchLostAfter)
            session.camera.callInProgress = { true }
            depart(.call)
            try await Task.sleep(for: .milliseconds(50))
            loseTouch()
            if inactive {
                try await written()
                resign()
                session.camera.callInProgress = { false }
                try await checkDiscarded()
            } else {
                try await wait("review") { session.videoReview != nil }
                session.camera.callInProgress = { false }
                session.discardReview()
            }
        }
    }

    // A banner leaves the app active. The microphone can go before the call is announced.
    func testCallAnnouncedAfterItTookTheMicrophoneDiscardsTheClip() async throws {
        for writing in [true, false] {
            try await open(writing ? .videoLimit : .capture)
            for released in [false, true] where writing || !released {
                session.settleTime = .seconds(60)
                _ = try await record(.locked)
                if released {
                    let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
                    shutter.actions?.up(try XCTUnwrap(shutter.actions?.down()))
                    try await wait("the end") { session.camera.isFinishingVideo }
                }
                interruptSound(.began)
                if released {
                    try await Task.sleep(for: .milliseconds(50))
                } else {
                    try await wait("the clip") { session.kept != nil && (session.kept?.result == nil) == writing }
                    checkHeld()
                }
                session.camera.callInProgress = { true }
                depart(.call)
                try await wait("no clip") { session.kept == nil && !recording }
                try await wait("no clear video") { try scratch.isEmpty }
                XCTAssertEqual(session.alert, VideoCaptureError.interrupted.localizedDescription)
                session.alert = nil
                session.camera.callInProgress = { false }
                try await wait("the camera again") { session.camera.state == .ready }
                XCTAssertNil(session.review)
            }
            try await close()
        }
    }

    // Both can arrive before the screen has noticed the first.
    func testCameraReturnsWhenAHeldClipIsDiscardedAtOnce() async throws {
        try await open()
        _ = try await record(.locked)
        interruptSound(.began)
        depart(.call)
        try await wait("no recording") { !recording }
        try await wait("no clip") { session.kept == nil }
        try await wait("the camera again") { session.camera.state == .ready && session.cameraIdle }
        XCTAssertNil(session.review)
        try await wait("no clear video") { try scratch.isEmpty }
    }

    // MARK: Siri and alarms

    // iOS can take the microphone or the touch well before it makes the app inactive.
    func testClipTheSystemEndedWaitsUntilTheAppStaysActive() async throws {
        try await open()
        for microphone in [true, false] {
            for inactive in [true, false] {
                session.settleTime = inactive ? .seconds(60) : .milliseconds(300)
                let loseTouch = try await record(microphone ? .locked : .touchLostAfter)
                let start = ContinuousClock.now
                if microphone { interruptSound(.began) } else { loseTouch() }
                try await wait("the end, \(microphone), \(inactive)") { session.kept != nil }
                checkHeld()
                XCTAssertEqual(session.camera.releaseTime == nil, microphone, "Only a finger releases")
                if inactive {
                    try await written()
                    checkHeld()
                    resign()
                    XCTAssertNotNil(session.kept)
                    checkHidden()
                    session.settleTime = .milliseconds(50)
                    _ = try await comeBack()
                } else {
                    try await wait("review") { session.videoReview != nil }
                    XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(300))
                    try await wait("the preview") { session.videoReview?.playing == true }
                }
                XCTAssertNil(session.alert)
                XCTAssertNil(session.kept)
                XCTAssertEqual(session.videoReview?.soundLost, microphone, "Review says why it ended")
                XCTAssertEqual(try scratch.count, 1)
                session.discardReview()
            }
        }
    }

    func testEndingARecordingYourselfOpensReviewAtOnce() async throws {
        try await open()
        session.settleTime = .seconds(60)
        for grip in [Grip.lifted, .locked] {
            _ = try await record(grip)
            if grip == .locked {
                let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
                shutter.actions?.up(try XCTUnwrap(shutter.actions?.down()))
            }
            XCTAssertNil(session.kept)
            try await wait("review") { session.videoReview != nil }
            XCTAssertEqual(session.videoReview?.soundLost, false)
            session.discardReview()
        }
    }

    // iOS may say nothing when sound stops arriving. The recorder notices, and the app may be about to
    // become inactive all the same.
    func testSoundThatStopsArrivingEndsTheRecordingAsALostMicrophone() async throws {
        try await open(.videoSoundLost)
        session.settleTime = .seconds(60)
        try await wait("camera") { session.camera.state == .ready && find(CameraShutter.Control.self)?.actions?.record != nil }
        let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
        let id = try XCTUnwrap(shutter.actions?.down())
        try await wait("the clip") { session.kept?.result != nil }
        checkHeld()
        shutter.actions?.up(id)
        resign()
        checkHidden()
        session.settleTime = .milliseconds(50)
        let review = try await comeBack()
        XCTAssertTrue(review.soundLost)
        XCTAssertTrue(review.draft.hasAudio)
        XCTAssertNil(session.alert)
    }

    // They take the microphone just as a call does, before or after the app becomes inactive.
    func testLosingTheMicrophoneWithoutACallKeepsTheClip() async throws {
        // This clip takes many seconds to write, so the app always becomes inactive first.
        try await open(.videoLimit)
        for soundFirst in [true, false] {
            _ = try await record(.locked)
            if soundFirst {
                interruptSound(.began)
                try await wait("the end") { session.kept != nil }
                resign()
            } else {
                resign()
                interruptSound(.began)
            }
            interruptSound(.ended)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertNotNil(session.kept)
            XCTAssertNil(session.kept?.result)
            checkHidden()
            if soundFirst {
                depart(.background)
                try await checkDiscarded()
            } else {
                try await wait("the clip", seconds: 60) { session.kept?.result != nil }
                let review = try await comeBack()
                XCTAssertFalse(review.soundLost, "The recording had already ended")
                XCTAssertNil(session.alert)
                session.discardReview()
            }
        }
        // The end of an earlier interruption does not stop a new recording.
        try await close()
        try await open()
        _ = try await record(.locked)
        interruptSound(.ended)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(recording)
        interruptSound(.began)
        try await wait("review without going inactive") { session.videoReview != nil }
        XCTAssertNil(session.alert)
    }

    // MARK: Replies

    func testReplyReturnsToTheSameFriendAndSends() async throws {
        try await openReply { .direct(try XCTUnwrap($0.inbox.friends.first).id) }
        let peer = try XCTUnwrap(session.inbox.friends.first)
        _ = try await record(.locked)
        resign()
        try await written()
        let review = try await comeBack()
        XCTAssertEqual(session.path.last, .capture(peer.id))
        XCTAssertTrue(review.hasAccess)
        await session.refresh()
        XCTAssertTrue(session.videoReview === review)
        await session.sendVideo(playback: .once, retention: .saved, to: .direct(peer.id), audience: nil, policy: peer.policy)
        XCTAssertNil(session.review)
        let sent = try await session.pairing.vault.inspect { state, _ in state.history.values.map(\.conversation) }
        XCTAssertEqual(sent, [.direct(peer.id)])
    }

    func testReplyHeldWhileTheAppStaysActiveKeepsItsRecipients() async throws {
        try await openReply { .direct(try XCTUnwrap($0.inbox.friends.first).id) }
        let peer = try XCTUnwrap(session.inbox.friends.first).id
        _ = try await record(.locked)
        interruptSound(.began)
        try await wait("the end") { session.kept != nil }
        await session.refresh()
        try await wait("review") { session.videoReview != nil }
        XCTAssertEqual(session.path.last, .capture(peer))
        await session.refresh()
        XCTAssertTrue(try XCTUnwrap(session.videoReview).hasAccess)
        try await close()

        try await openReply(.groupLake) { .group(try XCTUnwrap($0.inbox.groups.first).id) }
        let reviewed = try XCTUnwrap(session.photoReview)
        _ = try await record(.locked)
        interruptSound(.began)
        try await wait("the end") { session.kept != nil }
        await session.refresh()
        try await wait("review") { session.videoReview != nil }
        XCTAssertTrue(session.canReviewPhoto)
        XCTAssertEqual(session.photoReview?.roster, reviewed.roster)
    }

    func testReplyIsGoneIfVerificationChangedMeanwhile() async throws {
        try await openReply { .direct(try XCTUnwrap($0.inbox.friends.first).id) }
        let peer = try XCTUnwrap(session.inbox.friends.first).id
        _ = try await record(.locked)
        resign()
        try await written()
        try await session.pairing.vault.transaction { $0.suspend(peer) }
        activate()
        try await wait("the end of the wait") { session.kept == nil }
        XCTAssertNil(session.review)
        try await wait("no clear video") { try scratch.isEmpty }
        await session.refresh()
        XCTAssertNil(session.review)
    }

    func testGroupReplyKeepsItsAudienceAndNeedsNewMembersConfirmed() async throws {
        try await openReply(.groupChanging) { .group(try XCTUnwrap($0.inbox.groups.first).id) }
        guard case .capture(.group(let id)) = session.path.last else { return XCTFail("No group") }
        let reviewed = try XCTUnwrap(session.photoReview)
        _ = try await record(.locked)
        resign()
        XCTAssertNil(session.photoReview)
        try await written()
        _ = try await session.groups.refreshGroups()
        let review = try await comeBack()
        await session.refresh()
        XCTAssertTrue(session.canReviewPhoto)
        XCTAssertEqual(session.photoReview?.roster, reviewed.roster)
        let current = try XCTUnwrap(session.destination(for: id))
        XCTAssertEqual(current.change(since: reviewed), "Group members changed")
        await session.sendVideo(playback: .once, retention: .replay, to: .group(id), audience: current.roster, policy: nil)
        XCTAssertTrue(session.videoReview === review)
        let queued = try await session.pairing.vault.inspect { state, _ in state.videoOutbox.count }
        XCTAssertEqual(queued, 0)
    }

    func testGroupReplyIsGoneAfterLosingMembership() async throws {
        try await openReply(.groupLake) { .group(try XCTUnwrap($0.inbox.groups.first).id) }
        guard case .capture(.group(let id)) = session.path.last else { return XCTFail("No group") }
        _ = try await record(.held)
        resign()
        try await written()
        try await session.pairing.vault.transaction { $0.groups[id]?.archive() }
        activate()
        XCTAssertFalse(session.canReviewPhoto)
        await session.refresh()
        XCTAssertNil(session.kept)
        XCTAssertNil(session.review)
        try await wait("no clear video") { try scratch.isEmpty }
    }

    // MARK: Lock

    func testLockedRecordingEndsOnlyWithASecondPress() async throws {
        try await open()
        _ = try await record(.locked)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(recording)
        XCTAssertNil(session.review)
        let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
        let zoom = try XCTUnwrap(find(ZoomSurface.Control.self))
        // A swipe to another page would lose the clip.
        let pages = sequence(first: zoom as UIView, next: \.superview).compactMap { $0 as? UIScrollView }
        XCTAssertFalse(pages.isEmpty)
        XCTAssertTrue(pages.allSatisfy { !$0.panGestureRecognizer.isEnabled })
        zoom.zoom?(140)
        XCTAssertGreaterThan(session.camera.zoom, 1)
        let id = try XCTUnwrap(shutter.actions?.down())
        XCTAssertTrue(recording)
        shutter.actions?.up(id)
        try await wait("review") { session.videoReview != nil }
        XCTAssertFalse(recording)
        try await wait("pages to swipe again") { pages.allSatisfy(\.panGestureRecognizer.isEnabled) }
    }

    func testTabsHideOnlyWhileLockedHoweverTheRecordingEnds() async throws {
        try await open()
        _ = try await record(.held)
        XCTAssertFalse(session.recordingLocked)
        session.leave()
        try await checkDiscarded()
        for ending in ["finish", "inactive", "background", "microphone", "camera"] {
            _ = try await record(.locked)
            XCTAssertTrue(session.recordingLocked, ending)
            switch ending {
            case "finish":
                let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
                shutter.actions?.up(try XCTUnwrap(shutter.actions?.down()))
                XCTAssertTrue(session.recordingLocked, "Leaving now would still lose the clip")
                _ = try await reviewed()
            case "inactive":
                resign()
                XCTAssertFalse(session.recordingLocked)
                _ = try await comeBack()
            case "background":
                depart(.background)
                XCTAssertFalse(session.recordingLocked)
                try await checkDiscarded()
            case "microphone":
                interruptSound(.began)
                try await wait("review") { session.videoReview != nil }
            default:
                depart(.lostCamera)
                try await wait("the end") { !recording }
                session.alert = nil
            }
            try await wait("tabs after \(ending)") { !session.recordingLocked }
            session.discardReview()
            try await wait("camera") { session.camera.state == .ready && session.cameraIdle }
        }
    }

    // Review stops the camera. It can end before the camera screen has seen it.
    func testCameraRestartsAfterAReviewThatEndsAtOnce() async throws {
        try await open()
        try await wait("camera") { session.camera.state == .ready }
        let clip = try await SyntheticScenario.movie(session.pairing.vault.videoFiles, quality: .hd30, audio: true)
        session.finishCapture(clip, generation: session.camera.generation)
        XCTAssertNotNil(session.review)
        session.discardReview()
        XCTAssertNotEqual(session.camera.state, .ready)
        try await wait("the camera again", seconds: 3) { session.camera.state == .ready }
    }

    // VoiceOver starts without a finger on the shutter, and one more activation ends it.
    func testVoiceOverStartsAndEndsWithoutHolding() async throws {
        try await open()
        for locked in [false, true] {
            try await wait("camera") { find(CameraShutter.Control.self)?.actions?.record != nil }
            let shutter = try XCTUnwrap(find(CameraShutter.Control.self))
            shutter.actions?.record?()
            try await wait("recording") { recording && shutter.actions?.record == nil }
            if locked {
                let id = try XCTUnwrap(shutter.actions?.down())
                shutter.actions?.move(id, CGSize(width: 80, height: 0))
                shutter.actions?.up(id)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertTrue(recording)
            }
            XCTAssertTrue(shutter.accessibilityActivate())
            try await wait("review") { session.videoReview != nil }
            session.discardReview()
        }
    }
}
