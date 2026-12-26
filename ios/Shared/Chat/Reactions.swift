import Foundation

/// The same item on every phone that holds it. Both values come from inside the
/// item's own encryption. An ID supplied only by the relay never becomes one.
struct ItemReference: Codable, Hashable, Sendable {
    let author: UUID
    let message: UUID
}

/// One person's latest choice for an item. A removal stays with its revision
/// for as long as the item does, so an older choice arriving late can't return.
struct Reaction: Codable, Equatable, Sendable {
    enum Failure: Error { case unavailable, invalidEmoji }

    let emoji: String?
    let revision: UInt64
}

enum Emoji {
    static let defaults = ["❤️", "😂", "👍", "😮", "😢", "🔥"]
    private static let flagLetters: ClosedRange<Unicode.Scalar> = "\u{1F1E6}"..."\u{1F1FF}"
    /// Region codes with a flag. Those in the string have one without being an ISO region.
    private static let regions = Set(Locale.Region.isoRegions.map(\.identifier))
        .union("AC CP CQ DG EA EU IC TA UN XK".split(separator: " ").map(String.init))
    /// England, Scotland and Wales spell their region in invisible tags after a black flag. Any other
    /// tags could hide text.
    private static let subdivisions = Set(["gbeng", "gbsct", "gbwls"].map { region -> String in
        let tags = region.unicodeScalars.map { Unicode.Scalar(0xE0000 + $0.value)! }
        return String(String.UnicodeScalarView(["\u{1F3F4}"] + tags + ["\u{E007F}"]))
    })

    /// Exactly one emoji, fully spelled. A grapheme alone could also be a letter,
    /// a text-style symbol or an emoji carrying unrelated combining marks.
    static func isValid(_ value: String) -> Bool {
        guard value.count == 1, value.utf8.count <= 64 else { return false }
        let scalars = Array(value.unicodeScalars)
        if scalars.contains(where: flagLetters.contains) {
            guard scalars.count == 2, scalars.allSatisfy(flagLetters.contains) else { return false }
            let letters = scalars.map { Unicode.Scalar($0.value - flagLetters.lowerBound.value + 65)! }
            return regions.contains(String(String.UnicodeScalarView(letters)))
        }
        if subdivisions.contains(value) { return true }
        let parts = scalars.split(separator: "\u{200D}", omittingEmptySubsequences: false)
        // Hair only completes a person.
        guard let first = parts.first?.first, !isHair(first) else { return false }
        return parts.allSatisfy(isPicture)
    }

    /// These older emoji got skin tones in Emoji 17. An earlier iOS version doesn't know that.
    private static let laterModifierBases: Set<Unicode.Scalar> = ["\u{1F46F}", "\u{1F93C}"]

    private static func isHair(_ scalar: Unicode.Scalar) -> Bool { ("\u{1F9B0}"..."\u{1F9B3}").contains(scalar) }

    /// Unicode keeps these places for emoji. A friend's newer iPhone can send one that this iOS
    /// version has no properties for.
    private static func isFuture(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .unassigned &&
            (("\u{1F000}"..."\u{1FAFF}").contains(scalar) || ("\u{1FC00}"..."\u{1FFFD}").contains(scalar))
    }

    // One picture of a joined sequence, with an optional style or skin tone.
    private static func isPicture(_ part: ArraySlice<Unicode.Scalar>) -> Bool {
        guard let base = part.first, !base.properties.isEmojiModifier else { return false }
        let future = isFuture(base), style = Array(part.dropFirst())
        guard future || base.properties.isEmoji else { return false }
        if base.isASCII { return style == ["\u{FE0F}", "\u{20E3}"] } // Keycaps
        guard let first = style.first else { return future || base.properties.isEmojiPresentation }
        return style.count == 1 && (first == "\u{FE0F}" ||
            ((future || base.properties.isEmojiModifierBase || laterModifierBases.contains(base)) && first.properties.isEmojiModifier))
    }
}

extension ChatItem {
    /// Nil for a direct item saved by Build 6, which kept only a local ID.
    var reference: ItemReference? {
        if let group { return ItemReference(author: group.sender.id, message: group.messageID) }
        guard let directMessage, let author else { return nil }
        return ItemReference(author: author, message: directMessage)
    }

    /// Both phones have it, and a snap has been opened. Who can be told is a separate question.
    var takesReactions: Bool {
        guard reference != nil, !isNotice else { return false }
        // The relay has accepted it for at least one person.
        if outgoing { return status == .sent || (progress?.sent ?? 0) > 0 }
        return temporaryExpiry == nil || !isUnread
    }

    /// The rows of opened limited snaps stay until they expire.
    var canDelete: Bool {
        switch content {
        case .text, .photo(.saved, _), .video(.saved, _, _): true
        case .setting, .savedNotice, .photo, .video: false
        }
    }

    var hasReactions: Bool { reactions?.values.contains { $0.emoji != nil } == true }

    func reaction(of person: UUID?) -> String? { person.flatMap { reactions?[$0]?.emoji } }
}

enum ReactionSupport: Sendable { case ready, needsUpdate, unavailable }

extension LocalState {
    mutating func setDefaultReaction(_ emoji: String) throws {
        guard Emoji.isValid(emoji) else { throw Reaction.Failure.invalidEmoji }
        defaultReaction = emoji
    }

    func item(_ reference: ItemReference, in thread: ConversationID) -> ChatItem? {
        history.values.first { $0.conversation == thread && $0.reference == reference && !$0.isNotice }
    }

    /// How far this phone's own item got on its way to `peer`. A received item is already with everyone.
    func delivery(of item: ChatItem, to peer: UUID) -> SendStatus? {
        guard item.outgoing else { return .sent }
        return item.group == nil ? item.status : item.progress?.recipients[peer]
    }

    /// Both people were part of this conversation when the item was sent, and still are, with the
    /// same identities. In a group, a start revision covers one uninterrupted membership.
    func shares(_ item: ChatItem, with peer: UUID) -> Bool {
        guard canView(item), canMessage(peer, in: item.conversation) else { return false }
        guard let context = item.group else {
            return contacts[peer]?.suspensionGeneration == item.directGeneration
        }
        guard let roster = try? roster(for: context.groupID), roster.member(context.owner.id) == context.owner,
              let member = roster.member(peer) else { return false }
        return member.startRevision <= context.revision
    }

    /// Everyone to tell about a reaction to this item. Empty when it can't have one.
    func reactionPeers(for item: ChatItem, at now: Date) -> [UUID] {
        holders(of: item, at: now).filter { build7Peers?.contains($0) == true }
    }

    func reactionSupport(for item: ChatItem, at now: Date) -> ReactionSupport {
        let holders = holders(of: item, at: now)
        if holders.isEmpty { return .unavailable }
        return holders.contains { build7Peers?.contains($0) == true } ? .ready : .needsUpdate
    }

    /// Everyone else with this item, whatever version of Mirage they have.
    private func holders(of item: ChatItem, at now: Date) -> [UUID] {
        guard item.takesReactions, item.available(at: now), let me = try? enrolled().card.id else { return [] }
        let people = item.group.map { groups[$0.groupID]?.roster.members.map(\.id) ?? [] } ?? [item.peer]
        return people.filter { peer in
            guard peer != me, shares(item, with: peer) else { return false }
            let status = delivery(of: item, to: peer)
            return status == .sent || status == .queued
        }
    }

    func canReact(to item: ChatItem) -> Bool {
        !reactionPeers(for: item, at: Date()).isEmpty
    }

    /// Record this person's choice and queue it for everyone else. Nil removes it.
    mutating func react(_ emoji: String?, to id: UUID, now: Int64) throws {
        guard emoji.map(Emoji.isValid) != false else { throw Reaction.Failure.invalidEmoji }
        let me = try enrolled().card.id
        guard let item = history[id], let reference = item.reference else { throw Reaction.Failure.unavailable }
        let peers = reactionPeers(for: item, at: Date(timeIntervalSince1970: Double(now) / 1000))
        let current = item.reactions?[me]
        guard !peers.isEmpty, (current?.revision ?? 0) < .max else { throw Reaction.Failure.unavailable }
        guard current?.emoji != emoji else { return }
        let reaction = Reaction(emoji: emoji, revision: (current?.revision ?? 0) + 1)
        keep(reaction, from: me, on: id)
        queueReaction(reaction, to: reference, in: item.conversation, for: peers, now: now)
    }

    /// The highest revision wins, so repeats and reordering are harmless.
    mutating func keep(_ reaction: Reaction, from person: UUID, on id: UUID) {
        var reactions = history[id]?.reactions ?? [:]
        guard reaction.revision > reactions[person]?.revision ?? 0 else { return }
        reactions[person] = reaction
        history[id]?.reactions = reactions
        // One that was taken back has no notification to find the chat for.
        guard reaction.emoji != nil, person != account?.card.id, let item = history[id], item.outgoing else { return }
        reactionChats = (reactionChats ?? [:]).merging([person: item.conversation.rowKey()]) { $1 }
    }
}
