import UserNotifications

/// Runs for each notification before it appears: says who it is from, takes what has arrived, and puts the number on the
/// icon. Nothing of a message is in it.
final class NotificationService: UNNotificationServiceExtension {
    private let notices = PushNotices()

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler deliver: @escaping (UNNotificationContent) -> Void) {
        let notice = notices.begin(request.content, deliver: deliver)
        guard let names = PushNames.sharedFile.flatMap(PushNames.load),
              let note = names.note(request.content.userInfo[PushNames.field] as? String)
        else {
            notices.receive(for: notice)
            return
        }
        guard names.asked?[note.sender] != nil else {
            notice.describe { names.describe(note, in: $0) }
            notices.receive(for: notice)
            return
        }
        UNUserNotificationCenter.current().getDeliveredNotifications { [notices] shown in
            let isFirst = names.isFirst(note, among: shown.map(\.request.content))
            notice.describe { names.describe(note, first: isFirst, in: $0) }
            notices.receive(for: notice)
        }
    }

    override func serviceExtensionTimeWillExpire() { notices.end() }
}
