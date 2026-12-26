@preconcurrency import AVFoundation
import SwiftUI
import Synchronization
import XCTest
@testable import Mirage

#if DEBUG
/// The system takes the camera away and gives it back, as while a screenshot fills the screen. The two can
/// come at any moment, also while Mirage starts the camera. Only the lens is generated.
@MainActor
final class CameraInterruptionTests: XCTestCase {
    /// Answers each start when the test says so, as the capture queue does.
    @MainActor private final class Lens {
        private var starts: [CheckedContinuation<Bool, Never>] = []
        private(set) var asked = 0
        var isWaiting: Bool { !starts.isEmpty }

        func start() async -> Bool {
            asked += 1
            return await withCheckedContinuation { starts.append($0) }
        }

        func answer(_ ready: Bool) {
            if !starts.isEmpty { starts.removeFirst().resume(returning: ready) }
        }
    }

    /// Methods of AVFoundation that a test answers itself for a while.
    @MainActor private final class Replaced {
        private var originals: [(method: Method, code: IMP)] = []

        func method(_ name: String, of type: AnyClass?, with block: Any) {
            guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)) else { return XCTFail("No \(name)") }
            originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
        }

        func restore() {
            for (method, code) in originals.reversed() { method_setImplementation(method, code) }
            originals = []
        }
    }

    /// The simulator has no camera to take away. So the app's own session answers here as Apple's header describes
    /// an interrupted one: it isn't running, and once the interruption ends it runs by itself, unless it was told
    /// to stop.
    @MainActor private final class TakenSession {
        private final class Facts: Sendable {
            let now = Mutex((taken: true, wanted: true, running: false, told: 0))
        }

        private let facts = Facts()
        var isRunning: Bool { facts.now.withLock { $0.running } }
        var timesToldToStop: Int { facts.now.withLock { $0.told } }

        init(_ session: AVCaptureSession, in replaced: Replaced) {
            let facts = facts, id = ObjectIdentifier(session)
            func reads(_ value: @escaping @Sendable (Facts) -> Bool) -> @convention(block) (AVCaptureSession) -> Bool {
                { ObjectIdentifier($0) == id && value(facts) }
            }
            func does(_ change: @escaping @Sendable (Facts) -> Void) -> @convention(block) (AVCaptureSession) -> Void {
                { if ObjectIdentifier($0) == id { change(facts) } }
            }
            replaced.method("isRunning", of: AVCaptureSession.self, with: reads { $0.now.withLock { $0.running } })
            replaced.method("isInterrupted", of: AVCaptureSession.self, with: reads { $0.now.withLock { $0.taken } })
            replaced.method("startRunning", of: AVCaptureSession.self, with: does { $0.now.withLock { $0.wanted = true; $0.running = !$0.taken } })
            replaced.method("stopRunning", of: AVCaptureSession.self, with: does { $0.now.withLock { $0.wanted = false; $0.running = false; $0.told += 1 } })
        }

        /// What had the camera lets go of it.
        func giveBack(_ session: AVCaptureSession) {
            facts.now.withLock { $0.taken = false; $0.running = $0.wanted }
            CameraInterruptionTests.giveBack(session)
        }
    }

    private let namespace = UUID()
    private let lens = Lens()
    private var window: UIWindow?
    private var session: Session!
    private let replaced = Replaced()
    private var camera: Camera { session.camera }

    override func tearDown() async throws {
        session?.camera.simulatedStart = nil
        while lens.isWaiting { lens.answer(false) }
        replaced.restore()
        session?.leave()
        window?.isHidden = true
        window = nil
        session = nil
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    // MARK: Stage

    /// The camera page with a working camera. From here on the lens answers when it is told to.
    private func open() async throws {
        session = try await SyntheticScenario.capture.session(namespace: namespace)
        session.active = true // Without a sync.
        await session.refresh()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HomeView().environment(session!))
        window.isHidden = false
        self.window = window
        try await wait("the camera") { camera.state == .ready }
        camera.simulatedStart = { [lens] in await lens.start() }
    }

    private func wait(_ reason: String, file: StaticString = #filePath, line: UInt = #line,
                      until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(reason)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Everything that is on its way to the main actor and to the screen arrives.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    /// A screenshot fills the screen and is closed again.
    private func leaveAndReturn() async throws {
        session.setActive(false)
        try await settle()
        session.active = true
        try await wait("a start") { lens.isWaiting }
        XCTAssertEqual(camera.state, .starting)
    }

    private nonisolated static func lose(_ session: AVCaptureSession) {
        NotificationCenter.default.post(name: AVCaptureSession.wasInterruptedNotification, object: session, userInfo: [
            AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.videoDeviceInUseByAnotherClient.rawValue])
    }

    private nonisolated static func giveBack(_ session: AVCaptureSession) {
        NotificationCenter.default.post(name: AVCaptureSession.interruptionEndedNotification, object: session)
    }

    // MARK: While it starts

    func testACameraGivenBackDuringAStartThatFailsStartsAgain() async throws {
        try await open()
        try await leaveAndReturn()
        Self.giveBack(camera.captureSession)
        try await settle()
        lens.answer(false)
        try await wait("another start") { lens.isWaiting }
        lens.answer(true)
        try await wait("the camera") { camera.state == .ready }
        XCTAssertEqual(lens.asked, 2)
    }

    func testACameraTakenAndGivenBackDuringAStartStartsAgain() async throws {
        try await open()
        try await leaveAndReturn()
        Self.lose(camera.captureSession)
        Self.giveBack(camera.captureSession)
        try await wait("another start") { lens.asked == 2 }
        lens.answer(false) // The first one, which is over.
        lens.answer(true)
        try await wait("the camera") { camera.state == .ready }
        try await settle()
        XCTAssertEqual(lens.asked, 2)
    }

    /// The system took it while the app was inactive, so this start asks too early and nothing says why it fails.
    func testACameraGivenBackAfterAStartThatFailedStartsAgain() async throws {
        try await open()
        try await leaveAndReturn()
        lens.answer(false)
        try await wait("the notice") { camera.state == .unavailable }
        try await settle()
        XCTAssertEqual(lens.asked, 1, "Nothing to start yet")
        Self.giveBack(camera.captureSession)
        try await wait("another start") { lens.isWaiting }
        lens.answer(true)
        try await wait("the camera") { camera.state == .ready }
    }

    // MARK: No start too many

    func testAStartThatFailsByItselfIsNotRepeated() async throws {
        try await open()
        try await leaveAndReturn()
        lens.answer(false)
        try await wait("the notice") { camera.state == .unavailable }
        try await settle()
        XCTAssertEqual(lens.asked, 1)
        XCTAssertEqual(camera.state, .unavailable)
    }

    func testAnEndCountsOnlyForTheStartItCameIn() async throws {
        try await open()
        try await leaveAndReturn()
        Self.giveBack(camera.captureSession)
        try await settle()
        lens.answer(true)
        try await wait("the camera") { camera.state == .ready }
        try await settle()
        XCTAssertEqual(lens.asked, 1, "It works, so nothing starts it again")

        try await leaveAndReturn()
        lens.answer(false)
        try await wait("the notice") { camera.state == .unavailable }
        try await settle()
        XCTAssertEqual(lens.asked, 2, "What ended before this start doesn't repeat it")
    }

    // MARK: The page is left while something else has the camera

    func testATakenCameraIsToldToStop() async throws {
        session = try await SyntheticScenario.capture.session(namespace: namespace)
        await camera.start()
        let taken = TakenSession(camera.captureSession, in: replaced)
        camera.stop()
        try await wait("the session to be told") { taken.timesToldToStop > 0 }
    }

    /// Something takes the camera while its page shows, the page goes, and then the camera is free again.
    private func checkItStaysOff(after leaving: (Session) -> Void) async throws {
        try await open()
        let taken = TakenSession(camera.captureSession, in: replaced)
        Self.lose(camera.captureSession)
        try await wait("the notice") { camera.state == .unavailable }
        leaving(session)
        try await settle()
        taken.giveBack(camera.captureSession)
        try await settle()
        XCTAssertFalse(taken.isRunning, "The camera is on without its page")
        XCTAssertEqual(camera.state, .starting)
        XCTAssertEqual(lens.asked, 0)
    }

    func testATakenCameraStaysOffAfterItsPageIsLeft() async throws {
        try await checkItStaysOff { $0.page = .chats }
        let bar = try XCTUnwrap(tabBar(in: window))
        XCTAssertEqual(bar.items?[1].accessibilityValue, "Off")

        session.page = .camera
        try await wait("a start") { lens.isWaiting }
        lens.answer(true)
        try await wait("the camera") { camera.state == .ready }
    }

    func testATakenCameraStaysOffWhileTheAppIsInactive() async throws {
        try await checkItStaysOff { $0.setActive(false) }
    }

    private func tabBar(in view: UIView?) -> UITabBar? {
        view as? UITabBar ?? view?.subviews.lazy.compactMap { self.tabBar(in: $0) }.first
    }

    /// Whatever has the camera keeps it. Asking the session to run could make iOS announce an end and a new loss
    /// each time.
    func testATakenCameraIsNotAskedForAgainAndAgain() async throws {
        try await open()
        let capture = camera.captureSession
        for endIsAnnounced in [false, true] {
            var asked = 0
            camera.simulatedStart = {
                asked += 1
                if endIsAnnounced { Self.giveBack(capture) }
                Self.lose(capture)
                try? await Task.sleep(for: .milliseconds(20))
                return false
            }
            Self.lose(capture)
            try await wait("the notice") { camera.state == .unavailable }
            session.page = .chats
            try await settle()
            session.page = .camera
            try await wait("a start") { asked > 0 }
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(asked, 1, "Ends announced: \(endIsAnnounced)")
            XCTAssertEqual(camera.state, .unavailable)
        }
    }

    // MARK: A stop at once

    /// The page is left when its start is just on its way to the capture queue, while the threads for everything
    /// that isn't on the main actor are busy.
    func testAStopRightAfterAStartHasTheLastWord() async throws {
        session = try await SyntheticScenario.capture.session(namespace: namespace)
        let camera = camera, heard = Heard()
        // Without a lens, a real start gets as far as its first question to the session.
        camera.synthetic = nil
        let isRunning: @convention(block) (AVCaptureSession) -> Bool = { _ in heard.note("start"); return false }
        let stopRunning: @convention(block) (AVCaptureSession) -> Void = { _ in heard.note("stop") }
        let requestAccess: @convention(block) (AnyObject, NSString, @convention(block) (Bool) -> Void) -> Void = { _, _, answer in
            answer(true)
            DispatchQueue.main.async { camera.stop() }
        }
        replaced.method("isRunning", of: AVCaptureSession.self, with: isRunning)
        replaced.method("stopRunning", of: AVCaptureSession.self, with: stopRunning)
        replaced.method("requestAccessForMediaType:completionHandler:", of: object_getClass(AVCaptureDevice.self), with: requestAccess)
        for round in 1...5 {
            heard.all.withLock { $0 = [] }
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount + 2 { Task.detached(priority: .high) { usleep(20_000) } }
            await camera.start()
            try await wait("both") { heard.all.withLock { $0.count } == 2 }
            XCTAssertEqual(heard.all.withLock { $0 }, ["start", "stop"], "Round \(round)")
        }
    }

    /// What reaches the session on the capture queue. The preview asks it things as well.
    private final class Heard: Sendable {
        let all = Mutex<[String]>([])

        func note(_ call: String) {
            guard String(cString: __dispatch_queue_get_label(nil)) == "mirage.camera" else { return }
            all.withLock { $0.append(call) }
        }
    }

    // MARK: Order

    /// Handled the other way round, the camera would stay away. The system can announce the two on different
    /// threads, while the main one is busy.
    func testAnInterruptionIsHandledBeforeItsEnd() async throws {
        session = try await SyntheticScenario.capture.session(namespace: namespace)
        await camera.start()
        for round in 1...10 {
            let stops = camera.stops
            announceWhileBusy(round)
            try await wait("round \(round)") { camera.state == .unavailable }
            await Task.yield()
            XCTAssertEqual(camera.stops, stops + 1, "Round \(round)")
            await camera.start()
        }
    }

    private func announceWhileBusy(_ round: Int) {
        let capture = camera.captureSession, done = DispatchSemaphore(value: 0)
        let hurry: [DispatchQoS.QoSClass] = [.utility, .userInteractive]
        DispatchQueue.global(qos: hurry[round % 2]).async {
            Self.lose(capture)
            DispatchQueue.global(qos: hurry[(round + 1) % 2]).async {
                Self.giveBack(capture)
                done.signal()
            }
        }
        done.wait()
    }
}
#endif
