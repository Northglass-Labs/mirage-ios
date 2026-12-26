import Foundation
import Synchronization
import XCTest
@testable import Mirage

/// The app and the extension each have a lock of their own on the same folder, as two of them in one process have here:
/// the system tells them apart by who opened the file, not by the process.
final class RelayLockTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var app: RelayLock!

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        app = RelayLock(directory: folder)
    }

    override func tearDown() async throws {
        app = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)", line: line)
    }

    /// The app asks. Its flag turns true once it has the lock.
    private func ask() -> (asking: Task<Void, any Error>, taken: Flag) {
        let taken = Flag()
        return (Task { [app = app!] in
            try await app.takeForApp()
            taken.set()
        }, taken)
    }

    private final class Flag: Sendable {
        private let flag = Mutex(false)
        var value: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }

    func testTheExtensionCannotTakeItWhileTheAppHoldsIt() async throws {
        let other = RelayLock(directory: folder)
        try await app.takeForApp()
        XCTAssertFalse(other.tryForExtension())
        XCTAssertFalse(RelayLock(directory: folder).tryForExtension())
        try await app.takeForApp() // It has it already.
        app.release()
        XCTAssertTrue(other.tryForExtension())
        XCTAssertFalse(other.appAsked)
        XCTAssertFalse(RelayLock(directory: folder).tryForExtension(), "One push at a time")
        other.release()
        XCTAssertTrue(RelayLock(directory: folder).tryForExtension())
    }

    func testTheAppAsksAndWaitsUntilTheExtensionLetsGo() async throws {
        let holder = RelayLock(directory: folder)
        XCTAssertTrue(holder.tryForExtension())
        XCTAssertFalse(holder.appAsked)
        let (asking, taken) = ask()
        try await wait("asked") { holder.appAsked }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(taken.value)
        holder.release()
        // Another push that comes in between doesn't get it.
        XCTAssertFalse(RelayLock(directory: folder).tryForExtension())
        try await asking.value
        XCTAssertTrue(taken.value)
        XCTAssertFalse(RelayLock(directory: folder).tryForExtension())
        XCTAssertTrue(holder.appAsked, "Whoever looks again gets the same answer")
        app.release()
        // The next pass begins anew.
        XCTAssertTrue(holder.tryForExtension())
        XCTAssertFalse(holder.appAsked)
    }

    /// As the pass does, from several tasks at once.
    func testEveryoneInTheExtensionHearsThatTheAppAsked() async throws {
        let holder = RelayLock(directory: folder)
        XCTAssertTrue(holder.tryForExtension())
        let (asking, _) = ask()
        let heard = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<300 {
                        if holder.appAsked { return (0..<50).allSatisfy { _ in holder.appAsked } }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    return false
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(heard, Array(repeating: true, count: 8))
        holder.release()
        try await asking.value
    }

    /// The system does the same for a process that ends.
    func testAHolderThatIsGoneHoldsNobodyBack() async throws {
        var gone: RelayLock? = RelayLock(directory: folder)
        XCTAssertEqual(gone?.tryForExtension(), true)
        gone = nil
        try await app.takeForApp()
        app = nil
        XCTAssertTrue(RelayLock(directory: folder).tryForExtension())
    }

    /// The app was left again before it had the lock. Nobody may give way to it for ever.
    func testAnAppThatGivesUpAsksNoMore() async throws {
        let holder = RelayLock(directory: folder)
        for ends in ["cancelled", "released"] {
            XCTAssertTrue(holder.tryForExtension(), ends)
            let (asking, taken) = ask()
            try await wait("asked") { holder.appAsked }
            if ends == "cancelled" { asking.cancel() } else { app.release() }
            do {
                try await asking.value
                XCTFail("It has the lock, \(ends)")
            } catch is CancellationError {}
            holder.release()
            XCTAssertFalse(taken.value, ends)
            XCTAssertTrue(holder.tryForExtension(), ends)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(holder.appAsked, ends)
            holder.release()
        }
    }

    /// iOS can have suspended whoever holds it.
    func testAnAppThatWaitsTooLongGoesOnWithoutIt() async throws {
        let holder = RelayLock(directory: folder), app = RelayLock(directory: folder, limit: .milliseconds(300))
        XCTAssertTrue(holder.tryForExtension())
        for attempt in 1...2 {
            let start = ContinuousClock.now
            // Without a limit it would wait for ever, and the test with it.
            let end = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                app.release()
            }
            do {
                try await app.takeForApp()
                XCTFail("It has the lock, \(attempt)")
            } catch { XCTAssertEqual(error as? RelayLock.Failure, .timeout, "\(attempt): \(error)") }
            end.cancel()
            XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(300))
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
        }
        holder.release()
        // It asks nobody any more, and the next time it gets it.
        XCTAssertTrue(holder.tryForExtension())
        XCTAssertFalse(holder.appAsked)
        holder.release()
        try await app.takeForApp()
        XCTAssertFalse(holder.tryForExtension())
        app.release()
    }

    /// The store's folder is the store's to make. An empty one looks like a store that lost its database.
    func testItMakesNoFolderAndLeavesOnlyEmptyFiles() async throws {
        let missing = folder.appending(path: "Store"), nowhere = RelayLock(directory: missing)
        XCTAssertFalse(nowhere.tryForExtension())
        XCTAssertFalse(nowhere.appAsked)
        do {
            try await nowhere.takeForApp()
            XCTFail("There is nothing to lock")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])

        try await app.takeForApp()
        app.release()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isExcludedFromBackupKey])
        XCTAssertTrue(files.contains { $0.lastPathComponent == "relay.lock" }, "It stays for the next one")
        for file in files {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isExcludedFromBackupKey])
            XCTAssertEqual(values.fileSize, 0)
            XCTAssertEqual(values.isExcludedFromBackup, true)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }
}
