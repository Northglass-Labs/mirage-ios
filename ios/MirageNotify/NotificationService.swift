import UserNotifications

/// Runs for each notification before it appears, to say who it is from. It opens no message.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler deliver: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let names = PushNames.sharedFile.flatMap(PushNames.load),
              let note = names.note(content.userInfo[PushNames.field] as? String) else { return deliver(request.content) }
        guard names.asked?[note.sender] != nil else {
            names.describe(note, in: content)
            return deliver(content)
        }
        let thread = (note.group ?? note.sender).uuidString
        nonisolated(unsafe) let text = content, done = deliver
        UNUserNotificationCenter.current().getDeliveredNotifications { shown in
            names.describe(note, first: !shown.contains { $0.request.content.threadIdentifier == thread }, in: text)
            done(text)
        }
    }
}
