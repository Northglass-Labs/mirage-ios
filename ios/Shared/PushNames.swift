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
    }

    /// Where a notification carries its sealed note.
    static let field = "m"

    let key: Data
    var friends: [UUID: String] = [:]
    var members: [UUID: String] = [:]
    var groups: [UUID: String] = [:]
    /// They can already write, but this phone hasn't heard that the friendship is complete.
    var approved: Set<UUID> = []

    init(key: Data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) { self.key = key }

    func note(_ sealed: String?) -> Note? {
        guard let sealed, let bytes = Data(base64Encoded: sealed), key.count == 32,
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let clear = try? AES.GCM.open(box, using: SymmetricKey(data: key)) else { return nil }
        return try? JSONDecoder().decode(Note.self, from: clear)
    }

    /// Leaves the plain text of the relay where this phone knows no better.
    func describe(_ note: Note, in content: UNMutableNotificationContent) {
        let what = note.media ? "Sent a photo or video" : "New message"
        content.threadIdentifier = (note.group ?? note.sender).uuidString
        if let group = note.group {
            guard let title = groups[group] else { return }
            content.title = title
            content.body = members[note.sender].map { "\($0): \(what)" } ?? what
        } else if let name = friends[note.sender] {
            content.title = name
            content.body = what
        } else if !note.media, !approved.contains(note.sender) {
            // Nobody else can write, so it is a friend request.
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
