import Foundation

/// The emoji that stands for a group on every member's phone. Nil takes it away.
/// Anyone in the group can choose, as with the chat timer, and the latest choice counts.
struct GroupEmoji: Codable, Equatable, Sendable {
    let emoji: String?
    let at: Int64

    /// The one to keep. Phones that hear of the same choices in any order end up with the same one.
    static func newer(_ new: Self?, than old: Self?, now: Int64) -> Self? {
        // A clock far ahead must not make one choice last forever.
        guard let new, new.at > 0, new.at <= now + 300_000, new.emoji.map(Emoji.isValid) != false else { return old }
        guard let old else { return new }
        return (new.at, new.emoji ?? "") > (old.at, old.emoji ?? "") ? new : old
    }
}

extension GroupState {
    /// Nil if there is none, or this iPhone can't show it.
    var emoji: String? { icon?.emoji.flatMap { Emoji.canDraw($0) ? $0 : nil } }
}

extension LocalState {
    mutating func setGroupIcon(_ emoji: String?, for id: UUID, now: Int64) throws {
        guard let group = groups[id], group.active, let me = account?.card.id, emoji.map(Emoji.isValid) != false
        else { throw GroupService.Failure.conflict }
        guard group.icon?.emoji != emoji else { return }
        let icon = GroupEmoji(emoji: emoji, at: max(now, (group.icon?.at ?? 0) + 1))
        groups[id]?.icon = icon
        for member in group.roster.members where member.id != me {
            tell(member.id, in: .group(id)) { $0.icon = icon }
        }
    }

    /// A member said so, on its own or along with a message.
    mutating func adopt(_ icon: GroupEmoji?, for id: UUID, from peer: UUID, now: Int64) {
        guard let group = groups[id], group.active, group.roster.member(peer) != nil,
              canMessage(peer, in: .group(id)) else { return }
        groups[id]?.icon = GroupEmoji.newer(icon, than: group.icon, now: now)
    }
}
