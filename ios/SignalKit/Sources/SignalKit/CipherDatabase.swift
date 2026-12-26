import Foundation
@preconcurrency import GRDB
import Synchronization

public enum SQLValue: Sendable, Hashable { case null, integer(Int64), text(String), blob(Data) }

/// An SQLite file that SQLCipher encrypts, keyed and prepared as Signal does it. Its first 32 bytes are readable:
/// by them iOS knows an SQLite file, and doesn't end a suspended app for holding a lock on one.
///
/// Nothing else in this process may open the file or its `-shm`: closing any descriptor of a file gives up every lock
/// that the process has on it, SQLite's too.
public final class CipherDatabase: @unchecked Sendable {
    public enum Failure: Error, Equatable { case unreadable, busy }
    /// A 32-byte key and a 16-byte salt.
    public static let secretLength = 48
    private let pool: DatabasePool
    private let wait: TimeInterval
    private let owed = Mutex(false)
    private let isClosed = Mutex(false)

    /// True after a cut that failed, until one works: what it was to remove is still in the log.
    public var owesCut: Bool { owed.withLock { $0 } }

    /// Creates the file if it is missing. `wait` is how long a write waits for another process's lock.
    public init(file: URL, secret: Data, wait: TimeInterval = 5) throws {
        precondition(secret.count == Self.secretLength)
        var configuration = Configuration()
        configuration.busyMode = .timeout(wait)
        configuration.defaultTransactionKind = .immediate
        // It would ask iOS for background time of its own.
        configuration.automaticMemoryManagement = false
        configuration.prepareDatabase { database in
            let digits = secret.map { String(format: "%02x", $0) }.joined()
            do { try database.execute(sql: "PRAGMA key = \"x'\(digits)'\"") } catch {
                // This error has the statement in it, and so the key.
                throw Failure.unreadable
            }
            // As in Signal, a commit isn't synced, so the last ones can be lost if the phone loses power. Cutting the log
            // syncs both files, and so makes a deletion last.
            try database.execute(sql: """
                PRAGMA cipher_plaintext_header_size = 32;
                PRAGMA secure_delete = ON;
                PRAGMA checkpoint_fullfsync = ON;
                """)
            // Only an empty file takes this setting, and keeps it. So a file that was made without it stays as it is.
            if try Int.fetchOne(database, sql: "PRAGMA page_count") == 0 {
                try database.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
            }
        }
        self.wait = wait
        pool = try Self.translating { try DatabasePool(path: file.path, configuration: configuration) }
    }

    /// Takes the write lock at once (BEGIN IMMEDIATE). Rolls back if `body` throws.
    public func write<T>(_ body: (Access) throws -> T) throws -> T {
        try Self.translating { try pool.write { try body(Access(database: $0)) } }
    }

    public func read<T>(_ body: (Access) throws -> T) throws -> T {
        try Self.translating { try pool.read { try body(Access(database: $0)) } }
    }

    /// Cuts the log to nothing. It waits for no other process, but it does for this one's writer, who may be waiting
    /// for another process. So call it off the main thread. False if it failed, because of a reader in another process
    /// or for any other reason, such as a full disk.
    ///
    /// Deleted rows leave free pages in the file. `shrinking` gives them back first, and the file gets smaller with the
    /// cut. That isn't for every cut, as the next rows would use these pages again. If another process is writing, they
    /// stay until the next time. A file that was made without the setting for this keeps them.
    @discardableResult public func truncateLog(shrinking: Bool = false) -> Bool {
        pool.writeWithoutTransaction { database in
            var isCut = false
            do {
                try database.execute(sql: "PRAGMA busy_timeout = 0")
                defer { try? database.execute(sql: "PRAGMA busy_timeout = \(Int(wait * 1000))") }
                if shrinking { try? database.execute(sql: "PRAGMA incremental_vacuum") }
                try database.checkpoint(.truncate)
                isCut = true
            } catch {}
            owed.withLock { $0 = !isCut }
            return isCut
        }
    }

    /// Waits for what is running, and then gives up the file with every lock on it. Whatever is asked of it later fails.
    public func close() {
        isClosed.withLock { isClosed in
            // GRDB crashes if a closed pool is asked for its memory.
            guard !isClosed else { return }
            isClosed = true
            // The readers first, so that the last one to go can remove the empty log. The other way round it stays.
            pool.releaseMemory()
            do { try pool.close() } catch {
                // SQLite refuses while a statement is left, and GRDB has ended them all by now.
                assertionFailure("The store is still open")
            }
        }
    }

    public struct Access {
        fileprivate let database: Database

        public func run(_ sql: String, _ values: [SQLValue] = []) throws {
            try database.cachedStatement(sql: sql).execute(arguments: StatementArguments(values.map(\.stored)))
        }

        public func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
            let statement = try database.cachedStatement(sql: sql)
            let rows = try Row.fetchCursor(statement, arguments: StatementArguments(values.map(\.stored)))
            var result: [[SQLValue]] = []
            while let row = try rows.next() { result.append(try row.databaseValues.map(SQLValue.init)) }
            return result
        }
    }

    /// The app doesn't know GRDB's errors. A full disk is what it is for every other file.
    private static func translating<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as DatabaseError {
            switch error.resultCode {
            case .SQLITE_NOTADB, .SQLITE_CORRUPT: throw Failure.unreadable
            case .SQLITE_BUSY, .SQLITE_LOCKED: throw Failure.busy
            case .SQLITE_FULL: throw CocoaError(.fileWriteOutOfSpace)
            default: throw error
            }
        }
    }
}

private extension SQLValue {
    var stored: DatabaseValue {
        switch self {
        case .null: .null
        case .integer(let value): value.databaseValue
        case .text(let value): value.databaseValue
        case .blob(let value): value.databaseValue
        }
    }

    init(_ stored: DatabaseValue) throws {
        switch stored.storage {
        case .null: self = .null
        case .int64(let value): self = .integer(value)
        case .string(let value): self = .text(value)
        case .blob(let value): self = .blob(value)
        // Nothing here writes one.
        case .double: throw CipherDatabase.Failure.unreadable
        }
    }
}
