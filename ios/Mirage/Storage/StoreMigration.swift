import CryptoKit
import Foundation

/// The store of Builds 1 to 14: one sealed `snapshot`, its media beside it, a key that needs the iPhone unlocked.
struct LegacyStore: Sendable {
    static let standard = LegacyStore(directory: URL.applicationSupportDirectory.appending(path: "Mirage"),
                                      key: LegacyDeviceKey(account: "Mirage"))
    let directory: URL
    let key: LegacyDeviceKey

    /// Nil if there is none, or if its key is gone. Throws if it can't be read now.
    func load() throws -> LocalState? {
        guard let key = try key.load(), try FileManager.default.has(directory) else { return nil }
        return try SealedSnapshot(file: directory.appending(path: "snapshot")).load(key)
    }

    /// If this can't finish, the next launch does.
    fileprivate func remove() {
        for folder in [directory, directory.appendingPathExtension("creating")] { try? FileManager.default.removeItem(at: folder) }
        try? key.delete()
    }
}

/// Moves what Build 14 stored into the database. Until there is a database in the new place, the old store is the one
/// that counts, and an interrupted move starts over. After that the new one counts, and only the old one's removal is left.
enum StoreMigration {
    enum Step: CaseIterable { case staged, keyStored, published, oldRemoved }

    /// True if a store was moved. `after` lets a test stop it after any step.
    @discardableResult
    static func move(_ old: LegacyStore, to location: StoreLocation, key: DeviceKey,
                     after: (Step) throws -> Void = { _ in }) throws -> Bool {
        let files = FileManager.default, store = Store(directory: location.directory, scratch: location.scratch, deviceKey: key)
        let moving = Store(directory: location.directory.appendingPathExtension("moving"), scratch: location.scratch, deviceKey: key)
        if try files.has(moving.directory) { try files.removeItem(at: moving.directory) }
        guard try !store.hasDatabase() else {
            try remove(old, replacedBy: store)
            return false
        }
        guard let state = try old.load() else { return false }
        // A key without its database is from an interrupted move.
        try key.delete()
        let secret = DeviceKey.random()
        try moving.build(state, under: secret) { try copyMedia(from: old.directory, to: $0) }
        try after(.staged)
        try key.create(secret)
        try after(.keyStored)
        // Whatever made this folder, without a database it is no store.
        if try files.has(location.directory) { try files.removeItem(at: location.directory) }
        try files.moveItem(at: moving.directory, to: location.directory)
        try after(.published)
        try remove(old, replacedBy: store)
        try after(.oldRemoved)
        return true
    }

    /// Nothing brings the old one back, so the new one has to open first.
    private static func remove(_ old: LegacyStore, replacedBy store: Store) throws {
        if try FileManager.default.has(old.directory) {
            _ = try store.open()
            // Its files are on the disk by now, but its name there may not be. A phone that lost power after the removal
            // could then have neither. If this fails, the launch goes on all the same.
            try? ProtectedFiles.sync(folder: store.directory.deletingLastPathComponent())
        }
        old.remove()
    }

    /// Not what is in `scratch`: that is clear, and left over.
    private static func copyMedia(from old: URL, to new: URL) throws {
        let files = FileManager.default
        for folder in ["", "videos/staging", "videos/committed"] {
            let source = old.appending(path: folder), target = new.appending(path: folder)
            guard try files.has(source) else { continue }
            try files.createDirectory(at: target, withIntermediateDirectories: true)
            for name in try files.contentsOfDirectory(atPath: source.path) where UUID(uuidString: name) != nil {
                try files.copyItem(at: source.appending(path: name), to: target.appending(path: name))
            }
        }
        // A copy starts with the protection that its source has, and it can still be on its way to the disk.
        for name in try files.subpathsOfDirectory(atPath: new.path) {
            let item = new.appending(path: name)
            try ProtectedFiles.protect(item)
            if try files.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType == .typeRegular {
                try ProtectedFiles.sync(item)
            }
        }
    }
}
