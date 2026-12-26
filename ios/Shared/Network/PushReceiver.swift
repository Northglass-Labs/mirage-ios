import Foundation
import Synchronization

/// What the notification extension does for a push once the words are written. Nothing here creates, recovers or moves a
/// store: a push can come before the first launch, and before the app has moved the store of an older build.
enum PushReceiver {
    /// From the start of `didReceive`. After that a text in hand has five seconds more, and each of two writes can wait
    /// five for the app. iOS allows about thirty in all.
    static let budget: Duration = .seconds(15)
    /// A larger database stays closed here. Opening one holds every row twice for a moment, raw and decoded, and iOS ends
    /// an extension that needs too much memory: then not even the name appears. Not measured on a phone yet, and low on
    /// purpose until then.
    static let largestStore = 4 * 1024 * 1024

    /// The pushes of this process in their order, and the store that the first of them has open. iOS can hand over
    /// another one before that is done, and two open stores would take twice the memory.
    private static let turns = Mutex((line: [UUID](), vault: Vault?.none))

    /// Takes what has arrived, as far as the time allows. The number for the icon, also if that failed. Nil if the store
    /// wasn't opened: then this knows no number, or the app is here and sets its own. When it returns, nothing of it goes
    /// on, the store is closed and the relay is anyone's. So the notification comes after it.
    static func receive(location: StoreLocation = .standard(), deviceKey: DeviceKey? = nil, now: Date = .now,
                        deadline: ContinuousClock.Instant = .now + budget, stop: @escaping @Sendable () -> Bool,
                        transport: Relay.Transport? = nil) async -> Int? {
        let start = ContinuousClock.now, turn = UUID()
        turns.withLock { $0.line.append(turn) }
        defer { turns.withLock { $0.line.removeAll { $0 == turn } } }
        while turns.withLock({ $0.line.first != turn }) {
            guard !stop(), !Task.isCancelled else { return nil }
            if .now >= deadline, let vault = turns.withLock({ $0.vault }), let unread = await unread(in: vault) { return unread }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !stop() else { return nil }
        return await pass(at: location, deviceKey, now: now.addingTimeInterval((.now - start) / .seconds(1)),
                          deadline: deadline, stop: stop, transport: transport)
    }

    private static func pass(at location: StoreLocation, _ deviceKey: DeviceKey?, now: Date, deadline: ContinuousClock.Instant,
                             stop: @escaping @Sendable () -> Bool, transport: Relay.Transport?) async -> Int? {
        // Without a database not even the lock may be asked for, as that makes its files. SQLite loses its locks if anyone
        // else here opens the file, so this only looks.
        func size(_ name: String) -> Int? {
            let file = location.directory.appending(path: name)
            return try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
        }
        // If the app ended before it could cut its log, a part of the store is only there.
        guard let database = size("store.sqlite"), database + (size("store.sqlite-wal") ?? 0) <= largestStore
        else { return nil }
        let lock = RelayLock(directory: location.lockDirectory)
        guard lock.tryForExtension() else { return nil }
        // iOS ends a process that it suspends with a lock on a shared file. The database is an exception, and this isn't.
        defer { lock.release() }
        guard let vault = try? Vault(location: location, deviceKey: deviceKey, recovers: false) else { return nil }
        turns.withLock { $0.vault = vault }
        if let address = try? await vault.inspect({ state, _ in state.relayAddress }),
           let relay = try? Relay(base: address, transport: transport) {
            vault.removeArrivingFiles()
            _ = try? await Exchange(vault: vault, relay: relay)
                .receiveOnPush(now: now, deadline: deadline) { stop() || lock.appAsked }
        }
        let unread = await unread(in: vault)
        turns.withLock { $0.vault = nil }
        await vault.close()
        // iOS can use this process again after a suspension, which no connection survives.
        Relay.disconnect()
        return unread
    }

    private static func unread(in vault: Vault) async -> Int? {
        try? await vault.inspect { state, _ in state.unreadCount(now: .now) }
    }
}

/// Calls its handler the first time only.
final class Once<Value: Sendable>: Sendable {
    private let handler: Mutex<(@Sendable (Value) -> Void)?>

    init(_ handler: @escaping @Sendable (Value) -> Void) { self.handler = Mutex(handler) }

    func callAsFunction(_ value: Value) {
        let handler = handler.withLock { handler in
            defer { handler = nil }
            return handler
        }
        handler?(value)
    }
}
