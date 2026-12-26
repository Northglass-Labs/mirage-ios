import SignalKit
import XCTest

final class CipherDatabaseTests: XCTestCase {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: URL { folder.appending(path: "test.sqlite") }
    private var log: URL { folder.appending(path: "test.sqlite-wal") }
    private let secret = random(CipherDatabase.secretLength)

    private static func random(_ count: Int) -> Data { Data((0..<count).map { _ in .random(in: 0...255) }) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func open(wait: TimeInterval = 5) throws -> CipherDatabase {
        try CipherDatabase(file: file, secret: secret, wait: wait)
    }

    /// With a table that takes any value.
    private func openWithTable() throws -> CipherDatabase {
        let database = try open()
        try database.write { try $0.run("CREATE TABLE entries (key TEXT PRIMARY KEY, value)") }
        return database
    }

    private func entries(_ database: CipherDatabase) throws -> [[SQLValue]] {
        try database.read { try $0.rows("SELECT key, value FROM entries ORDER BY key") }
    }

    private func size(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }

    func testWhatIsWrittenIsReadBackWithTheSameSecret() throws {
        let values: [SQLValue] = [.null, .integer(.min), .text("é…"), .blob(Data([0, 1, 255])), .blob(Data()), .text("")]
        do {
            let database = try openWithTable()
            try database.write { access in
                for (index, value) in values.enumerated() {
                    try access.run("INSERT INTO entries VALUES (?, ?)", [.text("\(index)"), value])
                }
            }
        }
        let expected = values.enumerated().map { [SQLValue.text("\($0.offset)"), $0.element] }
        XCTAssertEqual(try entries(open()), expected)
    }

    func testAnotherSecretOpensNothing() throws {
        do {
            let database = try openWithTable()
            try database.write { try $0.run("INSERT INTO entries VALUES ('a', 1)") }
        }
        for wrong in [Self.random(48), secret.prefix(47) + [secret[47] ^ 1], Data([secret[0] ^ 1]) + secret.dropFirst()] {
            XCTAssertThrowsError(try CipherDatabase(file: file, secret: wrong)) {
                XCTAssertEqual($0 as? CipherDatabase.Failure, .unreadable)
            }
        }
        XCTAssertEqual(try entries(open()), [[.text("a"), .integer(1)]])
    }

    func testAFileThatIsNoDatabaseIsLeftAsItIs() throws {
        let bytes = Self.random(10_000)
        try bytes.write(to: file)
        XCTAssertThrowsError(try open()) { XCTAssertEqual($0 as? CipherDatabase.Failure, .unreadable) }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    /// iOS looks for the header before it ends a suspended app for a lock on the file.
    func testOnlyTheHeaderIsReadable() throws {
        let known = Self.random(64), database = try openWithTable()
        try database.write { try $0.run("INSERT INTO entries VALUES ('known', ?)", [.blob(known)]) }
        func check(_ url: URL) throws {
            let bytes = try Data(contentsOf: url)
            XCTAssertNil(bytes.range(of: known), url.lastPathComponent)
            XCTAssertNil(bytes.range(of: Data("entries".utf8)), url.lastPathComponent)
        }
        XCTAssertGreaterThan(try size(log), 0)
        try check(log)
        XCTAssertTrue(database.truncateLog())
        try check(file)
        XCTAssertEqual(try Data(contentsOf: file).prefix(16), Data("SQLite format 3\0".utf8))
        XCTAssertEqual(try entries(database), [[.text("known"), .blob(known)]])
    }

    func testDeletedRowsAreOverwrittenAndTheLogIsKeptApart() throws {
        let database = try open()
        func pragma(_ name: String) throws -> [[SQLValue]] { try database.write { try $0.rows("PRAGMA \(name)") } }
        XCTAssertEqual(try pragma("secure_delete"), [[.integer(1)]])
        XCTAssertEqual(try pragma("journal_mode"), [[.text("wal")]])
    }

    /// A commit isn't synced, as in Signal. Cutting the log is.
    func testOnlyCuttingTheLogSyncs() throws {
        let database = try open()
        func pragma(_ name: String) throws -> [[SQLValue]] { try database.write { try $0.rows("PRAGMA \(name)") } }
        XCTAssertEqual(try pragma("synchronous"), [[.integer(1)]])
        XCTAssertEqual(try pragma("fullfsync"), [[.integer(0)]])
        XCTAssertEqual(try pragma("checkpoint_fullfsync"), [[.integer(1)]])
    }

    func testCuttingTheLogLeavesNothingInIt() throws {
        let database = try openWithTable()
        XCTAssertGreaterThan(try size(log), 0)
        XCTAssertTrue(database.truncateLog())
        XCTAssertEqual(try size(log), 0)
        try database.write { try $0.run("INSERT INTO entries VALUES ('a', 1)") }
        XCTAssertGreaterThan(try size(log), 0)
        XCTAssertTrue(database.truncateLog())
        XCTAssertEqual(try size(log), 0)
        XCTAssertEqual(try entries(database), [[.text("a"), .integer(1)]])
    }

    private func setting(_ name: String, of database: CipherDatabase) throws -> [[SQLValue]] {
        try database.write { try $0.rows("PRAGMA \(name)") }
    }

    /// About 2 MB. Returns the size of the file then, and once the rows are gone and the log is cut as after any commit.
    private func fillAndEmpty(_ database: CipherDatabase) throws -> (full: Int, empty: Int) {
        try database.write { access in
            for index in 0..<500 { try access.run("INSERT INTO entries VALUES (?, ?)", [.text("\(index)"), .blob(Self.random(4_000))]) }
        }
        XCTAssertTrue(database.truncateLog())
        let full = try size(file)
        XCTAssertGreaterThan(full, 2_000_000)
        try database.write { try $0.run("DELETE FROM entries WHERE key != '7'") }
        XCTAssertTrue(database.truncateLog())
        return (full, try size(file))
    }

    func testANewFileGivesBackWhatDeletedRowsLeave() throws {
        let database = try openWithTable()
        XCTAssertEqual(try setting("auto_vacuum", of: database), [[.integer(2)]])
        XCTAssertEqual(try setting("auto_vacuum", of: open()), [[.integer(2)]], "It is the file's")
        let (full, empty) = try fillAndEmpty(database), kept = try entries(database)
        XCTAssertEqual(empty, full, "Not with every cut")
        XCTAssertTrue(database.truncateLog(shrinking: true))
        XCTAssertLessThan(try size(file), 100_000)
        XCTAssertEqual(try size(log), 0)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try entries(database), kept)
        XCTAssertEqual(try entries(open()), kept)
        XCTAssertEqual(try setting("integrity_check", of: database), [[.text("ok")]])
    }

    /// Made before new files had the setting. Nothing about it changes.
    func testAFileWithoutTheSettingWorksAsBefore() throws {
        let maker = try CipherDatabase(file: folder.appending(path: "maker.sqlite"), secret: secret)
        let key = secret.map { String(format: "%02x", $0) }.joined()
        try maker.write { access in
            try access.run("ATTACH DATABASE '\(file.path)' AS older KEY \"x'\(key)'\"")
            _ = try access.rows("PRAGMA older.cipher_plaintext_header_size = 32")
            try access.run("CREATE TABLE older.entries (key TEXT PRIMARY KEY, value)")
        }
        maker.close()
        let database = try open()
        XCTAssertEqual(try setting("auto_vacuum", of: database), [[.integer(0)]])
        let (full, _) = try fillAndEmpty(database), kept = try entries(database)
        XCTAssertTrue(database.truncateLog(shrinking: true))
        XCTAssertEqual(try size(file), full)
        XCTAssertEqual(try size(log), 0)
        XCTAssertEqual(try entries(database), kept)
        XCTAssertEqual(try entries(open()), kept)
        XCTAssertEqual(try setting("auto_vacuum", of: open()), [[.integer(0)]])
        XCTAssertEqual(try setting("integrity_check", of: database), [[.text("ok")]])
    }

    func testAWriteThatThrowsChangesNothing() throws {
        let database = try openWithTable()
        try database.write { try $0.run("INSERT INTO entries VALUES ('a', 1)") }
        XCTAssertThrowsError(try database.write { access in
            try access.run("UPDATE entries SET value = 2")
            try access.run("INSERT INTO entries VALUES ('b', 1)")
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try entries(database), [[.text("a"), .integer(1)]])
    }

    /// Runs a write on another thread and returns once it has the lock.
    private func hold(_ database: CipherDatabase, for seconds: TimeInterval) -> XCTestExpectation {
        let holding = expectation(description: "has the lock"), done = expectation(description: "wrote")
        Thread.detachNewThread {
            try? database.write { access in
                holding.fulfill()
                Thread.sleep(forTimeInterval: seconds)
                try access.run("INSERT INTO entries VALUES ('first', 1)")
            }
            done.fulfill()
        }
        wait(for: [holding], timeout: 5)
        return done
    }

    func testAWriteWaitsForAnotherOneAndSeesIt() throws {
        let first = try openWithTable(), second = try open()
        let done = hold(first, for: 0.5)
        let seen = try second.write { access in
            let seen = try access.rows("SELECT key FROM entries")
            try access.run("INSERT INTO entries VALUES ('second', 2)")
            return seen
        }
        XCTAssertEqual(seen, [[.text("first")]])
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try entries(first), [[.text("first"), .integer(1)], [.text("second"), .integer(2)]])
    }

    func testAWriteThatWaitsTooLongGivesUp() throws {
        let first = try openWithTable(), second = try open(wait: 0.2)
        let done = hold(first, for: 1)
        XCTAssertThrowsError(try second.write { try $0.run("INSERT INTO entries VALUES ('second', 2)") }) {
            XCTAssertEqual($0 as? CipherDatabase.Failure, .busy)
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try entries(second), [[.text("first"), .integer(1)]])
    }

    /// Cutting the log is a chore. It gives way at once, however long a write may wait.
    func testCuttingTheLogDoesNotWaitForAWrite() throws {
        let first = try openWithTable(), second = try open()
        let done = hold(first, for: 1)
        XCTAssertFalse(second.owesCut)
        let time = ContinuousClock().measure {
            XCTAssertFalse(second.truncateLog())
            XCTAssertFalse(second.truncateLog(shrinking: true))
        }
        XCTAssertTrue(second.owesCut)
        XCTAssertLessThan(time, .milliseconds(500))
        wait(for: [done], timeout: 5)
        XCTAssertTrue(second.truncateLog())
        XCTAssertFalse(second.owesCut)
        XCTAssertEqual(try size(log), 0)
        XCTAssertEqual(try second.write { try $0.rows("PRAGMA busy_timeout") }, [[.integer(5_000)]], "A write still waits")
    }
}
