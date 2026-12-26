import notify
import Synchronization

/// Tells every process of Mirage that something happened, and nothing else: a Darwin notification. Whoever posts it
/// hears it too, and several in a row can be heard as one.
final class ProcessSignal: Sendable {
    private let name: String
    private let tokens = Mutex<[Int32]>([])

    init(name: String) { self.name = name }

    deinit {
        for token in tokens.withLock({ $0 }) { notify_cancel(token) }
    }

    func post() { notify_post(name) }

    func observe(_ heard: @escaping @Sendable () -> Void) {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, .global(qos: .userInitiated)) { _ in heard() }
        if status == NOTIFY_STATUS_OK { tokens.withLock { [token] in $0.append(token) } }
    }
}
