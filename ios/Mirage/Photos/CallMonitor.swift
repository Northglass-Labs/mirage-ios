import CallKit

/// Siri, an alarm and a phone call all take the microphone in the same way. Only a call
/// discards a recording, and this tells which it was.
@MainActor
final class CallMonitor: NSObject, CXCallObserverDelegate {
    nonisolated static let began = Notification.Name("Mirage.CallMonitor.began")
    private let observer = CXCallObserver()

    var inProgress: Bool { observer.calls.contains { !$0.hasEnded } }

    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        if !call.hasEnded { NotificationCenter.default.post(name: Self.began, object: nil) }
    }
}
