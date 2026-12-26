import Foundation

/// The folder of a store, and who can read its key.
struct StoreLocation: Sendable, Equatable {
    let directory: URL
    /// The Keychain group the app and the extension share. Nil where there is no App Group.
    let keychainGroup: String?

    /// `<App Group container>/Store` with the group as Keychain group, or `Application Support/Store` without one.
    static func standard(appGroup: String? = Bundle.main.object(forInfoDictionaryKey: "MirageAppGroup") as? String) -> StoreLocation {
        guard let appGroup, !appGroup.isEmpty,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            return StoreLocation(directory: URL.applicationSupportDirectory.appending(path: "Store"), keychainGroup: nil)
        }
        // On iOS an app's groups are Keychain groups too.
        return StoreLocation(directory: container.appending(path: "Store"), keychainGroup: appGroup)
    }

    /// Tests and demo accounts: `Application Support/<id>`, no group.
    static func namespace(_ id: UUID) -> StoreLocation {
        StoreLocation(directory: URL.applicationSupportDirectory.appending(path: id.uuidString), keychainGroup: nil)
    }

    /// For the lock on the relay. Beside the store and not in it: the store can go as a whole, and a lock whose file was
    /// replaced holds nobody back.
    var lockDirectory: URL { directory.deletingLastPathComponent() }

    /// For clear recordings and chosen photos. Nothing readable goes to the folder that the extension shares.
    var scratch: URL {
        keychainGroup == nil ? directory.appending(path: "videos/scratch") : URL.applicationSupportDirectory.appending(path: "Scratch")
    }
}
