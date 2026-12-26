import Foundation

/// LocalState as the rows of its tables: one table per dictionary or set, one row per entry, and the table
/// "fields" with a row per remaining field. A row's value is the entry encoded as a property list.
enum StateRows {
    typealias Rows = [String: [String: Data]]            // table → key → value

    struct Diff: Sendable {
        var put: Rows = [:]
        var removed: [String: Set<String>] = [:]
        var isEmpty: Bool { put.isEmpty && removed.isEmpty }
    }

    private static let fields = "fields"
    static let tables = LocalState.places.filter(\.isTable).map(\.name) + [fields]

    static func rows(of state: LocalState) throws -> Rows {
        var diff = Diff()
        for place in LocalState.places { try place.compare(nil, state, &diff) }
        return diff.put
    }

    static func state(from rows: Rows) throws -> LocalState {
        var state = LocalState()
        for place in LocalState.places { try place.restore(rows, &state) }
        return state
    }

    /// Compares the typed values and encodes only the entries that differ.
    static func diff(from old: LocalState, to new: LocalState) throws -> Diff {
        var diff = Diff()
        for place in LocalState.places { try place.compare(old, new, &diff) }
        return diff
    }

    /// The chat, the place in it and the end of a history row, for its indexed columns.
    static func index(of item: ChatItem) -> (chat: String, position: Int64, ends: Int64?) {
        // Its times come from other phones. One that no number holds never ends.
        let ends = item.deadline.map { Int64(exactly: ($0.timeIntervalSince1970 * 1000).rounded(.up)) ?? .max }
        return (item.conversation.rowKey(), item.issuedAt, ends)
    }

    /// Where one stored property of LocalState goes, and how.
    struct Place: Sendable {
        let name: String
        let isTable: Bool
        /// Adds what differs. Without an old state, that is everything.
        fileprivate let compare: @Sendable (LocalState?, LocalState, inout Diff) throws -> Void
        fileprivate let restore: @Sendable (Rows, inout LocalState) throws -> Void
        let differs: @Sendable (LocalState, LocalState) -> Bool

        typealias Path<Value> = WritableKeyPath<LocalState, Value> & Sendable

        static func field<Value: Codable & Equatable & Sendable>(_ name: String, _ path: Path<Value>) -> Place {
            Place(name: name, isTable: false) { old, new, diff in
                guard old?[keyPath: path] != new[keyPath: path] else { return }
                diff.put[fields, default: [:]][name] = try encode(new[keyPath: path])
            } restore: { rows, state in
                if let row = rows[fields]?[name] { state[keyPath: path] = try decode(row) }
            } differs: { $0[keyPath: path] != $1[keyPath: path] }
        }

        /// It has no row while it is nil.
        static func optional<Value: Codable & Equatable & Sendable>(_ name: String, _ path: Path<Value?>) -> Place {
            Place(name: name, isTable: false) { old, new, diff in
                let before = old?[keyPath: path] ?? nil, after = new[keyPath: path]
                guard before != after else { return }
                if let after {
                    diff.put[fields, default: [:]][name] = try encode(after)
                } else {
                    diff.removed[fields, default: []].insert(name)
                }
            } restore: { rows, state in
                if let row = rows[fields]?[name] { state[keyPath: path] = try decode(row) as Value }
            } differs: { $0[keyPath: path] != $1[keyPath: path] }
        }

        static func table<Entries: RowEntries & Sendable>(_ name: String, _ path: Path<Entries>) -> Place {
            Place(name: name, isTable: true) { old, new, diff in
                try diff.add(new[keyPath: path], since: old?[keyPath: path] ?? Entries(), to: name)
            } restore: { rows, state in
                if let entries = rows[name] { state[keyPath: path] = try Entries(rows: entries) }
            } differs: { $0[keyPath: path] != $1[keyPath: path] }
        }

        /// Nil and empty are two states. A row of its name among the fields says that it is there without an entry.
        static func optionalTable<Entries: RowEntries & Sendable>(_ name: String, _ path: Path<Entries?>) -> Place {
            Place(name: name, isTable: true) { old, new, diff in
                let before = old?[keyPath: path] ?? nil, after = new[keyPath: path]
                try diff.add(after ?? Entries(), since: before ?? Entries(), to: name)
                switch (before?.isEmpty == true, after?.isEmpty == true) {
                case (false, true): diff.put[fields, default: [:]][name] = try encode(true)
                case (true, false): diff.removed[fields, default: []].insert(name)
                default: break
                }
            } restore: { rows, state in
                if let entries = rows[name], !entries.isEmpty {
                    state[keyPath: path] = try Entries(rows: entries)
                } else if rows[fields]?[name] != nil {
                    state[keyPath: path] = Entries()
                }
            } differs: { $0[keyPath: path] != $1[keyPath: path] }
        }
    }

    /// In a list, because a property list can't be a text or a number alone.
    fileprivate static func encode(_ value: some Encodable) throws -> Data { try PropertyListEncoder().encode([value]) }

    fileprivate static func decode<Value: Decodable>(_ row: Data) throws -> Value {
        guard let value = try PropertyListDecoder().decode([Value].self, from: row).first else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        return value
    }
}

private extension StateRows.Diff {
    mutating func add<Entries: RowEntries>(_ new: Entries, since old: Entries, to table: String) throws {
        // Equal ones mostly share their storage, and then this takes no time.
        guard new != old else { return }
        let (changed, gone) = try new.changes(since: old)
        if !changed.isEmpty { put[table] = changed }
        if !gone.isEmpty { removed[table] = gone }
    }
}

/// A dictionary or a set, a row for each entry.
protocol RowEntries: Equatable {
    init()
    init(rows: [String: Data]) throws
    var isEmpty: Bool { get }
    func changes(since old: Self) throws -> (put: [String: Data], removed: Set<String>)
}

extension Dictionary: RowEntries where Key: RowKey, Value: Codable & Equatable {
    init(rows: [String: Data]) throws {
        self.init(minimumCapacity: rows.count)
        for (key, row) in rows { self[try Key(rowKey: key)] = try StateRows.decode(row) }
    }

    func changes(since old: Self) throws -> (put: [String: Data], removed: Set<String>) {
        var put: [String: Data] = [:], removed: Set<String> = []
        for (key, value) in self where old[key] != value { put[try key.rowKey()] = try StateRows.encode(value) }
        for key in old.keys where self[key] == nil { removed.insert(try key.rowKey()) }
        return (put, removed)
    }
}

extension Set: RowEntries where Element: RowKey {
    init(rows: [String: Data]) throws { self = Set(try rows.keys.map(Element.init(rowKey:))) }

    func changes(since old: Self) throws -> (put: [String: Data], removed: Set<String>) {
        var put: [String: Data] = [:]
        for element in subtracting(old) { put[try element.rowKey()] = try StateRows.encode(element) }
        return (put, Set<String>(try old.subtracting(self).map { try $0.rowKey() }))
    }
}

/// What a row has as its key. The same value gives the same text on every launch.
protocol RowKey: Hashable, Codable, Sendable {
    init(rowKey: String) throws
    func rowKey() throws -> String
}

extension String: RowKey {
    init(rowKey: String) { self = rowKey }
    func rowKey() -> String { self }
}

extension UUID: RowKey {
    init(rowKey: String) throws {
        guard let id = UUID(uuidString: rowKey) else { throw CocoaError(.propertyListReadCorrupt) }
        self = id
    }

    func rowKey() -> String { uuidString }
}

extension ConversationID: RowKey {
    init(rowKey: String) throws {
        let parts = rowKey.split(separator: ".", maxSplits: 1).map(String.init)
        switch parts.first {
        case "direct" where parts.count == 2: self = .direct(try UUID(rowKey: parts[1]))
        case "group" where parts.count == 2: self = .group(try UUID(rowKey: parts[1]))
        default: throw CocoaError(.propertyListReadCorrupt)
        }
    }

    func rowKey() -> String {
        switch self {
        case .direct(let peer): "direct." + peer.uuidString
        case .group(let id): "group." + id.uuidString
        }
    }
}

extension Receipt: RowKey {
    init(rowKey: String) throws { self = try JSONDecoder().decode(Receipt.self, from: Data(rowKey.utf8)) }

    func rowKey() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}
