import Foundation

// The list receives only a timestamp, count and a fixed description.
struct ChatActivity: Sendable {
    enum Kind: String, Sendable {
        case queued = "Queued"
        case partial = "Partially sent"
        case failed = "Send failed"
        case timer = "Chat timer changed"
        case messageSent = "Message sent"
        case photoSent = "Photo sent"
        case newMessage = "New message"
        case messageReceived = "Message received"
        case newSnap = "New snap"
        case photoReceived = "Photo received"
    }

    let sent: Date
    let unread: Int
    let kind: Kind
    var label: String { kind.rawValue }

    init?(_ items: [ChatItem]) {
        guard let latest = items.max(by: ChatItem.earlier) else { return nil }
        sent = latest.sent
        unread = items.count(where: \.isUnread)
        kind = switch (latest.content, latest.status) {
        case (_, .queued): .queued
        case (_, .partial): .partial
        case (_, .failed): .failed
        case (.setting, _): .timer
        case (.text, .sent): .messageSent
        case (.photo, .sent): .photoSent
        case (.video, .sent): .messageSent
        case (.text, nil): latest.isUnread ? .newMessage : .messageReceived
        case (.photo, nil): latest.isUnread ? .newSnap : .photoReceived
        case (.video, nil): latest.isUnread ? .newSnap : .messageReceived
        }
    }
}

extension LocalState {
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
    fileprivate static func earlier(_ left: ChatItem, _ right: ChatItem) -> Bool {
        if left.issuedAt != right.issuedAt { return left.issuedAt < right.issuedAt }
        if (left.content == .setting) != (right.content == .setting) { return left.content == .setting }
        return left.id < right.id
    }

    func available(at now: Date) -> Bool {
        deadline.map { now < $0 } ?? true
    }

    var inline: Bool {
        switch content {
        case .text, .setting, .photo(.saved, nil): true
        case .photo, .video: false
        }
    }
}
