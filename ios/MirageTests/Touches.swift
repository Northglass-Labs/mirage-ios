import UIKit
import XCTest

/// Fingers on the screen. What a view does with a touch is up to UIKit and SwiftUI together, and no public
/// call tells which view would get it. So these go into the app's own queue, where the system puts them.
@MainActor
enum Touches {
    private enum Phase { case began, moved, ended }
    private struct Missing: Error { let name: String }

    static func tap(_ point: CGPoint, times: Int = 1, in window: UIWindow) async throws {
        for _ in 1...times {
            try send([point], .began, in: window)
            try await Task.sleep(for: .milliseconds(40))
            try send([point], .ended, in: window)
            try await Task.sleep(for: .milliseconds(70))
        }
    }

    /// One path for each finger. They move together.
    static func drag(_ paths: [(from: CGPoint, to: CGPoint)], in window: UIWindow) async throws {
        try send(paths.map(\.from), .began, in: window)
        for step in 1...12 {
            try await Task.sleep(for: .milliseconds(16))
            let part = CGFloat(step) / 12
            try send(paths.map { CGPoint(x: $0.from.x + ($0.to.x - $0.from.x) * part, y: $0.from.y + ($0.to.y - $0.from.y) * part) },
                     .moved, in: window)
        }
        try send(paths.map(\.to), .ended, in: window)
    }

    private static func function<T>(_ name: String, in library: String, as type: T.Type) throws -> T {
        guard let found = dlsym(dlopen(library, RTLD_NOW), name) else { throw Missing(name: name) }
        return unsafeBitCast(found, to: type)
    }

    private static func send(_ points: [CGPoint], _ phase: Phase, in window: UIWindow) throws {
        typealias Hand = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32,
                                         Double, Double, Double, Double, Double, Bool, Bool, UInt32) -> Unmanaged<CFTypeRef>
        typealias Finger = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32,
                                           Double, Double, Double, Double, Double, Bool, Bool, UInt32) -> Unmanaged<CFTypeRef>
        typealias Append = @convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void
        typealias SetInteger = @convention(c) (CFTypeRef, UInt32, Int) -> Void
        typealias SetWindow = @convention(c) (CFTypeRef, UInt32, Bool, Bool, CFString?, Double, Float) -> Void
        let kit = "/System/Library/Frameworks/IOKit.framework/IOKit"
        let board = "/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices"
        let setInteger = try function("IOHIDEventSetIntegerValue", in: kit, as: SetInteger.self)
        let integrated: UInt32 = 0xB0019 // On the display itself, not on a trackpad.
        let time = mach_absolute_time(), down = phase != .ended
        let change: UInt32 = phase == .moved ? 4 : 3 // The position, or whether it touches.

        let hand = try function("IOHIDEventCreateDigitizerEvent", in: kit, as: Hand.self)(
            nil, time, 3, 0, 0, change, 0, 0, 0, 0, 0, 0, false, down, 0).takeRetainedValue()
        setInteger(hand, integrated, 1)
        for (index, point) in points.enumerated() {
            let finger = try function("IOHIDEventCreateDigitizerFingerEvent", in: kit, as: Finger.self)(
                nil, time, UInt32(index + 1), UInt32(index + 2), change, point.x, point.y, 0, down ? 1 : 0, 0,
                down, down, 0).takeRetainedValue()
            setInteger(finger, integrated, 1)
            try function("IOHIDEventAppendEvent", in: kit, as: Append.self)(hand, finger, 0)
        }
        let selector = NSSelectorFromString("_contextId"), enqueue = NSSelectorFromString("_enqueueHIDEvent:")
        guard window.responds(to: selector), UIApplication.shared.responds(to: enqueue) else { throw Missing(name: "UIKit") }
        let context = unsafeBitCast(window.method(for: selector),
                                    to: (@convention(c) (AnyObject, Selector) -> UInt32).self)(window, selector)
        try function("BKSHIDEventSetDigitizerInfo", in: board, as: SetWindow.self)(hand, context, false, false, nil, 0, 0)
        UIApplication.shared.perform(enqueue, with: hand)
    }
}
