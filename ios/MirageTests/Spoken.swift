import UIKit
import XCTest

/// What VoiceOver would say on a screen.
@MainActor
enum Spoken {
    struct Element: Equatable {
        let label: String
        let value: String
        var isEnabled = true
    }

    /// SwiftUI describes its views only while something reads them.
    static func start() {
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(library, "_AXSSetAutomationEnabled") else { return }
        unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Void).self)(1)
    }

    static func elements(in object: NSObject) -> [Element] {
        objects(in: object).map {
            Element(label: $0.accessibilityLabel ?? "", value: $0.accessibilityValue ?? "",
                    isEnabled: !$0.accessibilityTraits.contains(.notEnabled))
        }
    }

    /// As a double tap with VoiceOver does it. False if there is nothing of that name.
    static func press(_ label: String, in object: NSObject) -> Bool {
        objects(in: object).last { $0.accessibilityLabel == label }?.accessibilityActivate() ?? false
    }

    /// Presses the button, and then the one of the same name in the question. That one listens to a finger only, so this
    /// does what it would do.
    static func confirm(_ label: String, in window: UIWindow, line: UInt = #line) async throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        XCTAssertTrue(press(label, in: window), line: line)
        func question() -> UIViewController? { window.rootViewController?.presentedViewController }
        for _ in 0..<500 where question() == nil { try await Task.sleep(for: .milliseconds(10)) }
        let asked = try XCTUnwrap(question() as? UIAlertController, "\(String(describing: question()))", line: line)
        let action = try XCTUnwrap(asked.actions.first { $0.title == label }, line: line)
        let handler = try XCTUnwrap(action.value(forKey: "handler"), line: line)
        asked.dismiss(animated: false)
        unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
    }

    /// Where it is on the screen.
    static func frame(of label: String, in object: NSObject) -> CGRect? {
        objects(in: object).last { $0.accessibilityLabel == label }?.accessibilityFrame
    }

    private static func objects(in object: NSObject) -> [NSObject] {
        // A list keeps the rows it has taken away.
        if (object as? UIView)?.isHidden == true { return [] }
        if object.isAccessibilityElement { return [object] }
        if let elements = object.accessibilityElements as? [NSObject], !elements.isEmpty {
            return elements.flatMap { objects(in: $0) }
        }
        return ((object as? UIView)?.subviews ?? []).flatMap { objects(in: $0) }
    }
}
