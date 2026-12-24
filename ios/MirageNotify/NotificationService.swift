import UserNotifications

/// Runs for each notification before it appears, to say who it is from. It opens no message.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler deliver: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let names = PushNames.sharedFile.flatMap(PushNames.load),
              let note = names.note(content.userInfo[PushNames.field] as? String) else { return deliver(request.content) }
        names.describe(note, in: content)
        deliver(content)
    }
}
