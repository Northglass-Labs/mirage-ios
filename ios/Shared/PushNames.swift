import CryptoKit
import Foundation
import UserNotifications

/// The names that this phone puts in its own notifications. Apple and the relay never see them.
/// The notification extension reads them, also while the phone is locked, so nothing else belongs here.
struct PushNames: Codable, Equatable {
    /// Which delivery a notification is about. The relay seals it for this phone.
    struct Note: Codable, Equatable {
        let sender: UUID
        var group: UUID?
        let media: Bool
        /// Missing from a relay that doesn't tell photos from videos.
        var video: Bool?
        /// Only for a reaction to something this phone sent: a "snap" or something in the "chat".
        var reaction: String?
    }

    /// Where a notification carries its sealed note.
    static let field = "m"

    let key: Data
    var friends: [UUID: String] = [:]
    var members: [UUID: String] = [:]
    var groups: [UUID: String] = [:]
    /// People this phone asked to be friends with. The first they send is their yes.
    /// Missing in a file from before Build 10.
    var asked: [UUID: String]?

    init(key: Data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) { self.key = key }

    func note(_ sealed: String?) -> Note? {
        guard let sealed, let bytes = Data(base64Encoded: sealed), key.count == 32,
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let clear = try? AES.GCM.open(box, using: SymmetricKey(data: key)) else { return nil }
        return try? JSONDecoder().decode(Note.self, from: clear)
    }

    /// Whether no earlier notification from the same chat is still there. A reaction isn't one: someone asked
    /// can react in a group before they answer.
    func isFirst(_ note: Note, among shown: [UNNotificationContent]) -> Bool {
        let thread = (note.group ?? note.sender).uuidString
        return !shown.contains {
            $0.threadIdentifier == thread && self.note($0.userInfo[Self.field] as? String)?.reaction == nil
        }
    }

    /// Leaves the plain text of the relay where this phone knows no better. `first` is what `isFirst` says.
    func describe(_ note: Note, first: Bool = true, in content: UNMutableNotificationContent) {
        let what = !note.media ? "a chat" : note.video.map { $0 ? "a video" : "a photo" } ?? "a photo or video"
        content.threadIdentifier = (note.group ?? note.sender).uuidString
        if let reaction = note.reaction {
            // In a group it can come from someone who is only a member there. It is never a friend request.
            guard let name = asked?[note.sender] ?? friends[note.sender] ?? members[note.sender] else { return }
            content.title = name
            content.body = reaction == "snap" ? "Reacted to your snap" : "Reacted to your message"
        } else if let group = note.group {
            guard let title = groups[group] else { return }
            content.title = title
            content.body = members[note.sender].map { "\($0) sent \(what)" } ?? "Sent \(what)"
        } else if let name = asked?[note.sender] {
            content.title = name
            content.body = first && !note.media ? "Accepted your friend request" : "Sent \(what)"
        } else if let name = friends[note.sender] {
            content.title = name
            content.body = "Sent \(what)"
        } else if !note.media {
            // Nobody else can write, so it is a friend request.
            if let name = members[note.sender] { content.title = name }
            content.body = "New friend request"
        }
    }

    // MARK: File

    /// Nil without an App Group, as in a build that isn't set up for notifications.
    static var sharedFile: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "MirageAppGroup") as? String, !group.isEmpty
        else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appending(path: "PushNames.json")
    }

    static func load(from file: URL) -> PushNames? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(PushNames.self, from: $0) }
    }

    func save(to file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var file = file, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }
}
