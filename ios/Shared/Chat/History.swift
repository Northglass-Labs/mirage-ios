import Foundation

enum ChatDuration: Int, CaseIterable, Codable, Sendable {
    case fiveMinutes = 300
    case oneHour = 3_600
    case oneDay = 86_400
    case sevenDays = 604_800
    case fourteenDays = 1_209_600
    case thirtyDays = 2_592_000
    case never = 0
}

struct ChatPolicy: Codable, Sendable, Equatable {
    static let initial = ChatPolicy(duration: .oneDay, revision: 0, author: nil)

    let duration: ChatDuration
    let revision: UInt64
    let author: UUID?

    func isValid(between first: UUID, and second: UUID) -> Bool {
        if revision == 0 { return self == .initial }
        return revision < .max && (author == first || author == second)
    }

    func supersedes(_ other: ChatPolicy) -> Bool {
        if revision != other.revision { return revision > other.revision }
        return (author?.uuidString ?? "") > (other.author?.uuidString ?? "")
    }

    // Every change counts one up. A longer step is made up, and one that ends near the
    // highest revision would leave no room for anyone to change the timer again.
    static let furthestStep: UInt64 = 1 << 32

    func isTooFarAhead(of known: ChatPolicy) -> Bool {
        revision > known.revision && revision - known.revision > Self.furthestStep
    }
}

// Keep the grant for this particular copy, including both membership periods.
// A future roster may no longer include the author or this device.
struct GroupMessageContext: Codable, Equatable, Sendable {
    let groupID: UUID
    let revision: UInt64
    let messageID: UUID
    let sender: GroupMember
    let owner: GroupMember

    func matches(_ roster: GroupAudience) -> Bool {
        groupID == roster.id && revision <= roster.revision &&
            revision >= max(sender.startRevision, owner.startRevision) &&
            roster.member(sender.id) == sender && roster.member(owner.id) == owner
    }

    /// The roster that this context belongs to vouches for the card.
    func matches(_ contact: Contact) -> Bool { !contact.changed && contact.card == sender.card }
}

struct ChatItem: Identifiable, Codable, Sendable, Equatable {
    enum Content: Codable, Sendable, Equatable {
        case text(String)
        case setting
        case photo(retention: Retention, seconds: Int?)
        case video(retention: Retention, playback: VideoPlayback, durationMS: Int)
        case savedNotice(SavedKind)
    }

    // Use local asset IDs for media. History never contains the media key.
    let id: UUID
    let peer: UUID
    var issuedAt: Int64
    let content: Content
    let policy: ChatPolicy?
    let temporaryExpiry: Date?
    var status: SendStatus?
    var seenAt: Date?
    var inferredNotice = false
    var group: GroupMessageContext?
    // A display grant for this authenticated copy, never a send or receive permission.
    var senderGeneration: UUID?
    var directAuthor: UUID?
    var progress: GroupProgress?
    // Only media sent by clients supporting open receipts has a token.
    var openToken: UUID?
    var openGeneration: UUID?
    var openNotified: Bool?
    var openTargets: [UUID: OpenTarget]?
    var openedBy: Set<UUID>?
    // The authenticated message ID of a direct text, photo or video. Group items
    // have theirs in the context. Build 6 kept neither value for direct items.
    var directMessage: UUID?
    var directGeneration: UUID?
    var reactions: [UUID: Reaction]?
    // Its author is told once, however often it's saved.
    var saveNotice: UUID?
    // Per person, by their own clock. Only the author has any, except for snaps in a group.
    var marks: [UUID: ItemTimes]?
    // What a text answers. The original keeps its own timer, so nothing of it is copied here.
    var reply: ItemReference?
    // The reply is about a story, which `history` never has.
    var answersStory: Bool?
    var openedCount: Int { openedBy?.count ?? 0 }

    var conversation: ConversationID { group.map { .group($0.groupID) } ?? .direct(peer) }
    var author: UUID? { group?.sender.id ?? directAuthor ?? (outgoing ? nil : peer) }
    var outgoing: Bool { status != nil }
    var isUnread: Bool { !outgoing && seenAt == nil }
    /// A line about the chat, not a message in it.
    var isNotice: Bool {
        switch content {
        case .setting, .savedNotice: true
        case .text, .photo, .video: false
        }
    }
    var sent: Date { Date(timeIntervalSince1970: Double(issuedAt) / 1000) }

    var deadline: Date? {
        if let temporaryExpiry { return temporaryExpiry }
        if case .savedNotice = content { return seenAt?.addingTimeInterval(86_400) }
        guard content != .setting, let policy, policy.duration != .never,
              let start = outgoing ? sent : seenAt else { return nil }
        return start.addingTimeInterval(TimeInterval(policy.duration.rawValue))
    }
}
