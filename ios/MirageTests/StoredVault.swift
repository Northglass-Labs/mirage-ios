import Foundation
import SignalKit
import XCTest
@testable import Mirage

/// The database of a vault, opened beside it as another process would.
struct StoredVault {
    let database: CipherDatabase

    init(_ namespace: UUID) throws {
        let key = try XCTUnwrap(DeviceKey(account: namespace.uuidString).load())
        let folder = URL.applicationSupportDirectory.appending(path: namespace.uuidString)
        database = try CipherDatabase(file: folder.appending(path: "store.sqlite"), secret: key.withUnsafeBytes { Data($0) })
    }

    /// Grows with every commit.
    func counter() throws -> SQLValue? {
        try database.read { try $0.rows("SELECT value FROM meta WHERE key = 'counter'") }.first?.first
    }

    func rows() throws -> [String: [[SQLValue]]] {
        try database.read { access in
            var rows: [String: [[SQLValue]]] = [:]
            for table in StateRows.tables { rows[table] = try access.rows("SELECT * FROM \(table) ORDER BY key") }
            return rows
        }
    }

    /// Stores what differs, but no messages, as a process does that ends before it can tell anyone.
    func store(_ state: LocalState, over old: LocalState) throws {
        let diff = try StateRows.diff(from: old, to: state)
        try database.write { access in
            for (table, rows) in diff.put {
                for (key, value) in rows {
                    try access.run("INSERT INTO \(table) (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                                   [.text(key), .blob(value)])
                }
            }
            for (table, keys) in diff.removed {
                for key in keys { try access.run("DELETE FROM \(table) WHERE key = ?", [.text(key)]) }
            }
            try access.run("UPDATE meta SET value = value + 1 WHERE key = 'counter'")
        }
    }

    /// While it isn't, everything that a vault does fails.
    func setReadable(_ readable: Bool) throws {
        try database.write {
            try $0.run("UPDATE meta SET value = CAST(value AS \(readable ? "INTEGER" : "TEXT")) WHERE key = 'counter'")
        }
    }
}
