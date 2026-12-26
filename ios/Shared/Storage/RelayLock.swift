import Foundation
import Synchronization

/// One process talks to the relay at a time, and the app goes first.
///
/// Two empty files lie beside the store, and stay there. Whoever talks to the relay has locked `relay.lock`. An app that
/// waits for its turn has locked `relay.ask`. The system frees what a process held when it ends, however it ends, so
/// nobody waits for one that is gone.
final class RelayLock: Sendable {
    private struct State {
        /// This one talks to the relay.
        var held: LockFile?
        /// The app asks.
        var asking: LockFile?
        /// Finds out whether the app asks.
        var probe: LockFile?
        var asked = false
        /// Changes with every release. Whoever asked before one doesn't want it any more.
        var turn = 0
    }
    enum Failure: Error { case timeout }
    private let directory: URL
    /// How long the app waits.
    private let limit: Duration
    private let state = Mutex(State())

    /// The folder that the store is in, and not the store's own: that one can go as a whole, and a lock whose file was
    /// replaced holds nobody back. A pass that is asked to let go is over well before the usual limit. Whoever still has the
    /// lock then is suspended, and maybe never goes on.
    init(directory: URL, limit: Duration = .seconds(30)) {
        self.directory = directory
        self.limit = limit
    }

    private func file(_ name: String) throws -> LockFile { try LockFile(directory.appending(path: name)) }

    /// Asks an extension that holds it to let go, and waits for it. Throws a `CancellationError` if it isn't wanted any
    /// more. After any other error, the app can talk to the relay all the same: whatever two of them receive is stored once.
    func takeForApp() async throws {
        let turn = state.withLock { $0.turn }, end = ContinuousClock.now + limit
        do {
            while try !state.withLock({ try take(&$0, turn) }) {
                guard .now < end else { throw Failure.timeout }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            state.withLock { if $0.turn == turn { $0.asking = nil } }
            throw error
        }
    }

    private func take(_ state: inout State, _ turn: Int) throws -> Bool {
        try Task.checkCancellation()
        guard state.turn == turn else { throw CancellationError() }
        guard state.held == nil else { return true }
        if state.asking == nil {
            // It fails while an extension looks there, which is over at once. The next round asks again.
            let asking = try file("relay.ask")
            if asking.lock() { state.asking = asking }
        }
        let relay = try file("relay.lock")
        guard relay.lock() else { return false }
        state.held = relay
        state.asking = nil
        return true
    }

    /// False while the app holds it or asks for it, or while another push has it.
    func tryForExtension() -> Bool {
        state.withLock { state in
            guard state.held == nil, let probe = try? file("relay.ask"), probe.lock(shared: true),
                  let relay = try? file("relay.lock"), relay.lock() else { return false }
            probe.unlock()
            state.held = relay
            state.probe = probe
            state.asked = false
            return true
        }
    }

    /// True once the app has asked, and from then on: also after `release()`, until the lock is taken again. The
    /// extension looks between deliveries.
    var appAsked: Bool {
        state.withLock { state in
            if let probe = state.probe, !state.asked {
                if probe.lock(shared: true) { probe.unlock() } else { state.asked = true }
            }
            return state.asked
        }
    }

    /// Also ends a wait for it.
    func release() {
        state.withLock { state in
            state.held = nil
            state.asking = nil
            state.probe = nil
            state.turn += 1
        }
    }
}

/// An open file. The lock goes with it, and is not shared with whoever else has opened the same one, in this process
/// either.
private final class LockFile: Sendable {
    private let descriptor: Int32

    init(_ url: URL) throws {
        let isNew = !FileManager.default.fileExists(atPath: url.path)
        descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if isNew { try? ProtectedFiles.protect(url) }
    }

    deinit { close(descriptor) }

    /// Never waits.
    func lock(shared: Bool = false) -> Bool { flock(descriptor, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 }
    func unlock() { flock(descriptor, LOCK_UN) }
}
