import Foundation

/// How the app opens its store. Only the app may move an older one, so the extension has none of this.
extension Vault {
    init(namespace: UUID? = nil,
         deviceKey: DeviceKey? = nil,
         videoCapacity: @escaping VideoFiles.Capacity = VideoFiles.capacity,
         writeFile: @escaping FileWriter = { try $0.write(to: $1, options: $2) },
         beforeCommit: @escaping @Sendable () throws -> Void = {}) throws {
        try self.init(location: namespace.map(StoreLocation.namespace) ?? .standard(), deviceKey: deviceKey,
                      moving: namespace == nil ? .standard : nil,
                      videoCapacity: videoCapacity, writeFile: writeFile, beforeCommit: beforeCommit)
    }

    /// Recovers. Moves an older store here, if there is one, before anything is opened. `moving` has no default: without
    /// the older one, this would create an empty store, and the next launch would take the older one for moved and delete it.
    init(location: StoreLocation,
         deviceKey: DeviceKey? = nil,
         moving old: LegacyStore?,
         videoCapacity: @escaping VideoFiles.Capacity = VideoFiles.capacity,
         writeFile: @escaping FileWriter = { try $0.write(to: $1, options: $2) },
         pauseBeforeCut: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(750)) },
         beforeCommit: @escaping @Sendable () throws -> Void = {}) throws {
        try self.init(location: location, deviceKey: deviceKey, recovers: true, first: { key in
            if let old { try StoreMigration.move(old, to: location, key: key) }
        }, videoCapacity: videoCapacity, writeFile: writeFile, pauseBeforeCut: pauseBeforeCut, beforeCommit: beforeCommit)
    }
}
