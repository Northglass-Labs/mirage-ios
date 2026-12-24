import Foundation

struct GroupSummary: Identifiable, Sendable {
    let id: UUID
    let title: String
    let emoji: String?
    let activity: ChatActivity?
    let memberCount: Int
    let active: Bool
    let isCreator: Bool
    let canSend: Bool
    let missingChecks: [UUID]
    let pending: GroupChange.Operation?

    init?(_ group: GroupState, state: LocalState, activity: ChatActivity?) {
        let roster = group.roster
        guard let me = try? state.enrolled().card, roster.member(me.id)?.card == me else { return nil }
        id = roster.id
        title = group.title
        emoji = group.emoji
        self.activity = activity
        memberCount = roster.members.count
        active = group.active
        isCreator = group.creator == me.id
        pending = state.pendingGroupChanges?[roster.id]?.request.operation
        canSend = (try? state.audience(for: roster.id)) != nil
        missingChecks = group.active ? roster.members.map(\.id).filter {
            $0 != me.id && !state.canMessage($0, in: .group(roster.id))
        } : []
    }
}

// Keep the actual roster out of Chats. Resolve names only on this iPhone.
struct GroupDetails: Sendable {
    struct Person: Identifiable, Sendable {
        let id: UUID
        let name: String
        let localName: String?
        let isMe: Bool
        let creator: Bool
        let friend: Bool
        let review: GroupReview?
        let canSend: Bool
        let compared: Bool
        let waiting: Bool
        let comparedByThem: Bool
        let changed: Bool

        var status: String {
            if changed { return "Identity changed" }
            if canSend { return compared ? "Verified" : "Connected" }
            return waiting ? "Waiting for verification" : "Needs verification"
        }
    }

    let roster: GroupAudience
    let active: Bool
    let members: [Person]
    private(set) var notice: String?
    let pending: GroupChange.Operation?
    let removing: UUID?
    let canAddMembers: Bool
    private let names: [UUID: String]

    var id: UUID { roster.id }
    var creator: Person? { members.first(where: \.creator) }
    var needsChecks: Bool { members.contains { !$0.canSend } }
    func name(_ id: UUID) -> String { names[id] ?? "Member · \(id.uuidString.prefix(6))" }

    init?(_ id: UUID, state: LocalState) {
        guard let group = state.groups[id], let me = try? state.enrolled().card,
              let owner = group.roster.member(me.id), owner.card == me else { return nil }
        if group.active {
            guard let current = try? state.roster(for: id) else { return nil }
            roster = current
        } else {
            roster = group.roster
        }
        active = group.active
        let request = state.pendingGroupChanges?[id]?.request
        pending = request?.operation
        removing = request?.target?.id
        canAddMembers = group.active && group.creator == me.id && request == nil && group.pendingPolicy == nil &&
            group.roster.members.allSatisfy { person in
                person.id == me.id || (state.contacts[person.id]?.card == person.card &&
                    state.contacts[person.id]?.trusted(in: id) == true)
            }

        var ids = Set(roster.members.map(\.id))
        ids.formUnion(state.history.values.compactMap { $0.conversation == .group(id) ? $0.author : nil })
        let old = group.previous.last.flatMap { $0.expiresAt > Date() ? $0 : nil }
        if let old, old.roster.member(me.id) == owner { ids.formUnion(old.roster.members.map(\.id)) }
        let names = state.groupDisplayNames(including: ids)
        self.names = names
        members = roster.members.map { member in
            let peer = member.id, contact = state.contacts[peer]
            let review = group.active ? try? state.review(for: member.card, in: id) : nil
            let localProof = review.map { group.proofs.contains($0.proof) } == true
            return Person(id: peer, name: names[peer] ?? "Member", localName: state.friendNames?[peer],
                          isMe: peer == me.id, creator: peer == group.creator, friend: contact?.isFriend == true,
                          review: review, canSend: peer == me.id || state.canMessage(peer, in: .group(id)),
                          compared: contact?.comparedLocally == true || localProof, waiting: localProof,
                          comparedByThem: contact?.remoteVerified == true
                            || review.map { group.proofs.contains($0.proof.reversed) } == true,
                          changed: peer != me.id && (contact?.changed == true || contact?.card != member.card))
        }
        // Only the last committed transition in this period, never a pending
        // edit, an old period, or an introduction's historical participant list.
        notice = nil
        guard group.active, let old, old.roster.member(me.id) == owner else { return }
        let previous = Set(old.roster.members), current = Set(roster.members)
        let added = Set(current.subtracting(previous).map(\.id))
        let removed = Set(previous.subtracting(current).map(\.id))
        let joined = added.subtracting(removed).compactMap { names[$0] }.sorted()
        let returned = added.intersection(removed).compactMap { names[$0] }.sorted()
        let left = removed.subtracting(added).compactMap { names[$0] }.sorted()
        var lines: [String] = []
        if !joined.isEmpty { lines.append("\(joined.formatted(.list(type: .and))) joined this group.") }
        if !returned.isEmpty { lines.append("\(returned.formatted(.list(type: .and))) rejoined this group.") }
        if !left.isEmpty {
            lines.append("\(left.formatted(.list(type: .and))) \(left.count == 1 ? "is" : "are") no longer in this group.")
        }
        if !lines.isEmpty { notice = lines.joined(separator: " ") }
    }
}

extension LocalState {
    // Use the same local labels in the picker and roster. Include unselected
    // friends, so picking one of two namesakes never drops the distinguishing ID.
    func groupDisplayNames(including extra: Set<UUID> = [], friendsOnly: Bool = false) -> [UUID: String] {
        guard let me = account?.card.id else { return [:] }
        let labels = friendNames ?? [:]
        var ids = friendsOnly ? Set(contacts.values.filter(\.isFriend).map(\.card.id))
                              : extra.union(labels.keys).union(contacts.keys)
        ids.insert(me)
        func base(_ id: UUID) -> String {
            if id == me { return "You" }
            return labels[id] ?? (contacts[id]?.isFriend == true ? "Friend" : "Member")
        }
        let collisions = Dictionary(grouping: ids) { base($0).lowercased() }
        var names: [UUID: String] = [:]
        for id in ids {
            let name = base(id)
            let others = collisions[name.lowercased()] ?? []
            if id == me || (others.count == 1 && labels[id] != nil) {
                names[id] = name
                continue
            }
            var length = 6
            while others.contains(where: { $0 != id && $0.uuidString.prefix(length) == id.uuidString.prefix(length) }) {
                length += 1
            }
            names[id] = "\(name) · \(id.uuidString.prefix(length))"
        }
        return names
    }
}
