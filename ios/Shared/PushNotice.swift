import Synchronization
import UserNotifications

/// The notification of one push. It appears exactly once: when the pass is over or when iOS says that the time is up,
/// whichever comes first, with what is known by then.
final class PushNotice: Sendable {
    /// Nobody changes the content that is in one, so any thread may read it.
    private struct Words: @unchecked Sendable {
        let content: UNNotificationContent

        func changed(by change: (UNMutableNotificationContent) -> Void) -> Words {
            guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return self }
            change(copy)
            return Words(content: copy)
        }
    }
    /// For what is received with it.
    let deadline = ContinuousClock.now + PushReceiver.budget
    private let words: Mutex<Words>
    private let deliver: Once<Words>
    private let ended = Mutex(false)

    init(_ content: UNNotificationContent, deliver: @escaping (UNNotificationContent) -> Void) {
        words = Mutex(Words(content: content))
        // iOS takes it from any thread.
        nonisolated(unsafe) let deliver = deliver
        self.deliver = Once { deliver($0.content) }
    }

    /// iOS's time is up. Whatever still goes on for this push is for nobody.
    var hasEnded: Bool { ended.withLock { $0 } }

    func describe(_ change: (UNMutableNotificationContent) -> Void) {
        words.withLock { $0 = $0.changed(by: change) }
    }

    /// Without a number the one on the icon stays.
    func appear(unread: Int?) {
        let words = words.withLock { $0 }
        deliver(unread.map { unread in words.changed { $0.badge = unread as NSNumber } } ?? words)
    }

    /// Waits for nobody.
    func end() {
        ended.withLock { $0 = true }
        appear(unread: nil)
    }
}

/// The notifications of the extension that haven't appeared. iOS can use it for several pushes, also at once, and calls
/// it from any thread.
final class PushNotices: Sendable {
    typealias Receive = @Sendable (_ deadline: ContinuousClock.Instant, _ stop: @escaping @Sendable () -> Bool) async -> Int?
    private let waiting = Mutex<[PushNotice]>([])
    private let receive: Receive

    init(receive: @escaping Receive = { await PushReceiver.receive(deadline: $0, stop: $1) }) { self.receive = receive }

    /// As soon as iOS hands it over: its time runs from here.
    func begin(_ content: UNNotificationContent, deliver: @escaping (UNNotificationContent) -> Void) -> PushNotice {
        let notice = PushNotice(content, deliver: deliver)
        waiting.withLock { $0.append(notice) }
        return notice
    }

    /// Once its words are written. It appears when that is over.
    @discardableResult func receive(for notice: PushNotice) -> Task<Void, Never> {
        Task {
            notice.appear(unread: await receive(notice.deadline) { notice.hasEnded })
            waiting.withLock { $0.removeAll { $0 === notice } }
        }
    }

    /// iOS says that the time is up, but not for which one.
    func end() {
        for notice in waiting.withLock({ $0 }) { notice.end() }
    }
}
