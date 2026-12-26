import XCTest

/// `ios/Shared` is compiled into the app and into the notification extension, which has no screen.
final class SharedCodeTests: XCTestCase {
    private let code = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func files(in folder: String = "Shared") throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: code.appending(path: folder).path).filter { $0.hasSuffix(".swift") }
    }

    private func text(of name: String, in folder: String = "Shared") throws -> String {
        try String(contentsOf: code.appending(path: folder).appending(path: name), encoding: .utf8)
    }

    /// The first line that imports a screen module, however it does: with an attribute or an access level, a part of the
    /// module or one type of it, or inside `#if canImport`. A comment imports nothing.
    private func screenImport(in text: String) -> String? {
        let kinds = "struct|class|enum|protocol|typealias|func|let|var"
        let modules = "SwiftUI|UIKit|AVFoundation|PhotosUI|PencilKit|VisionKit"
        return text.range(of: #"(?m)^[^/\n]*\bimport\s+((\#(kinds))\s+)?(\#(modules))\b"#, options: .regularExpression)
            .map { String(text[$0]) }
    }

    func testNoScreenCodeIsShared() throws {
        let names = try files()
        // What the extension receives with. Without it, there would be nothing here to look at.
        for name in ["Storage/Vault.swift", "Storage/RelayLock.swift", "Network/Exchange.swift", "Network/PushPass.swift",
                     "Network/Relay.swift", "Chat/Marks.swift", "Chat/Thread.swift"] {
            XCTAssertTrue(names.contains(name), "\(name) is not shared")
        }
        for name in names { XCTAssertNil(screenImport(in: try text(of: name)), name) }
    }

    /// A push can come before the first launch of an update. An extension that opened the store for recovery would create
    /// an empty one, and the app would then take the older store for moved and delete it. So nothing here recovers unless
    /// the call says so, and nothing in the extension says so.
    func testRecoveryIsNeverADefault() throws {
        XCTAssertTrue(try text(of: "Storage/Vault.swift").contains("recovers: Bool"))
        XCTAssertTrue(try files(in: "MirageNotify").contains("NotificationService.swift"))
        for folder in ["Shared", "MirageNotify"] {
            for name in try files(in: folder) {
                XCTAssertNil(try text(of: name, in: folder).range(of: #"\brecovers:\s*(Bool\s*=|true\b)"#, options: .regularExpression),
                             "\(folder)/\(name)")
            }
        }
    }

    /// Whoever opened the app's store without a word about the older one would create an empty one, and the next launch
    /// would take the older one for moved and delete it.
    func testNothingSkipsTheMoveByDefault() throws {
        let text = try text(of: "Storage/AppVault.swift", in: "Mirage")
        XCTAssertTrue(text.contains("moving old: LegacyStore?"))
        XCTAssertNil(text.range(of: #"\bmoving old:[^,]*="#, options: .regularExpression))
    }

    /// The page in Settings that says whose code is in the app, and under which license.
    func testEveryPackageIsOnTheLicensePage() throws {
        struct Resolved: Decodable {
            struct Pin: Decodable {
                struct State: Decodable { let version: String }
                let identity: String, state: State
            }
            let pins: [Pin]
        }
        let resolved = code.appending(path: "Mirage.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        let pins = try JSONDecoder().decode(Resolved.self, from: Data(contentsOf: resolved)).pins
        XCTAssertGreaterThanOrEqual(pins.count, 3)
        let settings = try XCTUnwrap(Bundle.main.url(forResource: "Settings", withExtension: "bundle"))
        func rows(of page: String) throws -> [[String: Any]] {
            let data = try Data(contentsOf: settings.appending(path: "\(page).plist"))
            let content = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return try XCTUnwrap(content?["PreferenceSpecifiers"] as? [[String: Any]], page)
        }
        let root = try rows(of: "Root"), notes = root.compactMap { $0["FooterText"] as? String }
        for pin in pins {
            XCTAssertTrue(notes.contains { $0.lowercased().contains("\(pin.identity) \(pin.state.version)") }, pin.identity)
        }
        let pages = root.compactMap { $0["File"] as? String }
        XCTAssertGreaterThan(pages.count, pins.count, "The emoji have a license too")
        for page in pages { XCTAssertFalse(try rows(of: page).isEmpty, page) }
    }

    func testEveryWayToImportIsFound() {
        for line in ["import SwiftUI", "@preconcurrency import AVFoundation", "@testable import UIKit", "import class UIKit.UIImage",
                     "    import PencilKit", "@preconcurrency  @_exported public import PhotosUI", "import UIKit.UIApplication",
                     "#if canImport(VisionKit)\nimport VisionKit\n#endif", "import Foundation; import UIKit"] {
            XCTAssertNotNil(screenImport(in: "import Foundation\n\(line)\nstruct Something {}\n"), line)
        }
        for line in ["import Foundation", "// A file with a view would import SwiftUI", "import UIKitten", "let important = UIKit"] {
            XCTAssertNil(screenImport(in: line), line)
        }
    }
}
