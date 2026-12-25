import Foundation

enum ConversationID: Codable, Hashable, Sendable {
    case direct(UUID)
    case group(UUID)
}

struct GroupMember: Codable, Hashable, Sendable {
    let card: Card
    let period: UUID
    let startRevision: UInt64
    var id: UUID { card.id }

    init(card: Card, period: UUID, startRevision: UInt64 = 1) {
        self.card = card
        self.period = period
        self.startRevision = startRevision
    }
}

struct GroupAudience: Codable, Equatable, Sendable {
    let id: UUID
    let revision: UInt64
    let members: [GroupMember]
    var policy: ChatPolicy
    // A local review can bind a replacement setting even when the former
    // author's duration couldn't be verified. Never include in introductions.
    var unavailablePolicy: PolicyStamp?

    func member(_ id: UUID) -> GroupMember? { members.first { $0.id == id } }
}

struct GroupState: Codable, Equatable, Sendable {
    var title: String
    let creator: UUID
    var roster: GroupAudience
    var active = true
    var proofs: Set<GroupProof> = []
    var pendingConfirmations: [PendingGroupConfirmation] = []
    var introduction: GroupIntroduction?
    var introductionPacketID: Data?
    var appliedTimer: GroupReceipt?
    var pendingPolicy: PolicyStamp?
    var proposedPolicy: ChatPolicy?
    var previous: [PreviousRoster] = []
    var icon: GroupEmoji?

    var stamp: PolicyStamp { pendingPolicy ?? PolicyStamp(roster.policy) }
}

struct GroupIntroduction: Codable, Equatable, Sendable {
    let creator: UUID
    let recipient: UUID
    let title: String
    let roster: GroupAudience
    /// Earlier builds leave these out and ignore them.
    var icon: GroupEmoji?
    /// Usernames as the creator knows them, never nicknames.
    var names: [UUID: String]?
}

struct PreviousRoster: Codable, Equatable, Sendable {
    let roster: GroupAudience
    var proofs: Set<GroupProof>
    let expiresAt: Date
}

struct PendingGroupChange: Codable, Equatable, Sendable {
    let owner: Card
    let creator: UUID
    let request: GroupChange
    let introduction: GroupIntroduction?
    let generations: [UUID: UUID]
}
