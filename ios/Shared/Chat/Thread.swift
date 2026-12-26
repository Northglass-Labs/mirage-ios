import Foundation

// No content, sender, recipient identifiers or receipt tokens reach the list.
struct ChatActivity: Sendable {
    enum Kind: String, Sendable {
        case queued = "Queued"
        case partial = "Partially sent"
        case failed = "Send failed"
        case timer = "Chat timer changed"
        case photoSaved = "Saved your photo"
        case videoSaved = "Saved your video"
        case messageSent = "Message sent"
        case photoSent = "Photo sent"
        case videoSent = "Video sent"
        case newMessage = "New message"
        case messageReceived = "Message received"
        case newSnap = "New snap"
        case photoReceived = "Photo received"
        case newVideo = "New video"
        case videoReceived = "Video received"
    }

    let sent: Date
    let unread: Int
    /// Unopened photos and videos, which can be opened from Chats.
    let snaps: Int
    let kind: Kind
    let opened: String?
    /// For a text you sent.
    let stage: ChatItem.Stage?

    // Keep the media type in the spoken label even when the icon supplies it visually.
    var label: String {
        if kind == .messageSent, stage == .read || stage == .delivered { return "Message \(compactLabel.lowercased())" }
        guard let opened else { return kind.rawValue }
        switch kind {
        case .photoSent: return "Photo \(opened.lowercased())"
        case .videoSent: return "Video \(opened.lowercased())"
        default: return "\(kind.rawValue) · \(opened)"
        }
    }

    var compactLabel: String {
        switch kind {
        case .photoSent, .videoSent: opened ?? "Sent"
        case .messageSent: stage == .read ? "Opened" : stage == .delivered ? "Delivered" : "Sent"
        case .messageReceived, .photoReceived, .videoReceived: "Received"
        default: label
        }
    }

    func age(at now: Date) -> String { MessageTime.age(sent, now: now) }

    init?(_ items: [ChatItem]) {
        guard let latest = items.max(by: ChatItem.earlier) else { return nil }
        sent = latest.sent
        unread = items.count(where: \.isUnread)
        snaps = items.count(where: \.isUnopenedSnap)
        opened = latest.openedLabel
        stage = latest.stage
        kind = switch (latest.content, latest.status) {
        case (_, .queued): .queued
        case (_, .partial): .partial
        case (_, .failed): .failed
        case (.setting, _): .timer
        case (.savedNotice(.photo), _): .photoSaved
        case (.savedNotice(.video), _): .videoSaved
        case (.text, .sent): .messageSent
        case (.photo, .sent): .photoSent
        case (.video, .sent): .videoSent
        case (.text, nil): latest.isUnread ? .newMessage : .messageReceived
        case (.photo, nil): latest.isUnread ? .newSnap : .photoReceived
        case (.video, nil): latest.isUnread ? .newVideo : .videoReceived
        }
    }
}

extension LocalState {
    /// The number on the Chats tab and on the app icon: what others sent and nobody has opened or read, as far as this
    /// phone may still show it. The notification extension counts with this too, before a sweep has taken out what ended.
    func unreadCount(now: Date) -> Int {
        history.values.count { $0.isUnread && $0.available(at: now) && canView($0) }
    }

    /// Keep keys out of thread snapshots. Resolve only the authorized local copy
    /// for the active conversation, using its own retention deadline.
    func video(for id: UUID, in thread: ConversationID, now: Date) -> VideoDescriptor? {
        guard let item = history[id], case .video = item.content, item.conversation == thread,
              item.available(at: now), canView(item), let descriptor = videos[id],
              descriptor.manifest == videoAssets[id] else { return nil }
        return descriptor
    }
}

struct VerifiedThread: Sendable {
    let thread: ConversationID
    let access: ViewingAccess
    let policy: ChatPolicy
    var items: [ChatItem]

    init?(for peer: UUID?, state: LocalState, vault: isolated Vault) {
        guard let peer else { return nil }
        self.init(for: .direct(peer), state: state, vault: vault)
    }

    init?(for thread: ConversationID, state: LocalState, vault: isolated Vault) {
        guard let me = try? state.enrolled().card else { return nil }
        switch thread {
        case .direct(let peer):
            guard state.canMessage(peer, in: thread) else { return nil }
            policy = state.policy(for: peer)
        case .group(let id):
            guard let group = state.groups[id], group.roster.id == id,
                  group.roster.member(me.id)?.card == me else { return nil }
            policy = group.roster.policy
        }
        self.thread = thread
        access = vault.viewingAccess(for: thread)
        items = state.history.values.filter { $0.conversation == thread && state.canView($0) }
            .sorted(by: ChatItem.earlier)
    }
}

extension ChatItem {
    // Only a receipt for sent media counts. Reading our own saved copy has no effect.
    var openedLabel: String? {
        guard openedCount > 0, outgoing else { return nil }
        switch content {
        case .text, .setting, .savedNotice: return nil
        case .photo, .video: break
        }
        guard group != nil else { return status == .sent ? "Opened" : nil }
        guard let progress, openedCount <= progress.sent else { return nil }
        return "Opened by \(openedCount) of \(progress.recipients.count)"
    }

    /// In its row, where the count stands beside the time and the names are in the details.
    var openedTitle: String? { openedLabel == nil ? nil : "Opened" }

    /// How many people in a group have opened it, until all have. Only beside "Opened": the longer title
    /// of one that didn't get to everybody has the count already.
    var openedTally: String? {
        guard status == .sent, openedLabel != nil, group != nil, let progress, openedCount < progress.recipients.count else { return nil }
        return "\(openedCount)/\(progress.recipients.count)"
    }

    fileprivate static func earlier(_ left: ChatItem, _ right: ChatItem) -> Bool {
        if left.issuedAt != right.issuedAt { return left.issuedAt < right.issuedAt }
        if (left.content == .setting) != (right.content == .setting) { return left.content == .setting }
        return left.id < right.id
    }

    func available(at now: Date) -> Bool {
        deadline.map { now < $0 } ?? true
    }

    var isUnopenedSnap: Bool {
        switch content {
        case .photo, .video: isUnread
        case .text, .setting, .savedNotice: false
        }
    }

    /// A saved video with nothing left to discover shows its first frame, like a saved photo.
    var showsFrame: Bool {
        guard case .video(.saved, _, _) = content else { return false }
        return outgoing || seenAt != nil
    }

    var inline: Bool {
        switch content {
        case .text, .setting, .savedNotice, .photo(.saved, nil): true
        case .photo, .video: false
        }
    }
}
