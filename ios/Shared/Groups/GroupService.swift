import Foundation
import SignalKit

struct GroupService: Sendable {
    enum Failure: Error { case invalidTitle, invalidSelection, conflict }
    let vault: Vault
    let relay: Relay

    static func validTitle(_ title: String) -> Bool {
        (1...128).contains(title.utf8.count) && title == title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func create(title: String, icon: String? = nil, peers: [UUID]) async throws -> UUID {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validTitle(title) else { throw Failure.invalidTitle }
        let (account, retry) = try await vault.inspect { state, _ in
            let account = try state.enrolled()
            let retry = state.pendingGroupChanges?.values.first {
                $0.owner == account.card && $0.request.operation == .create && $0.introduction?.title == title
                    && $0.introduction?.icon?.emoji == icon
                    && $0.generations.count == peers.count && Set($0.generations.keys) == Set(peers)
            }
            return (account, retry)
        }
        if let retry {
            try await submit(retry, account: account)
            return retry.request.groupID
        }
        let id = UUID()
        try await introduce(id, title: title, icon: icon, expected: nil, peers: peers)
        return id
    }

    func replace(_ expected: GroupAudience, peers: [UUID]) async throws {
        let me = try await vault.inspect { state, _ in try state.enrolled().card.id }
        let prior = Set(expected.members.map(\.id)).subtracting([me])
        if peers.count + 1 == prior.count, Set(peers).count == peers.count,
           Set(peers).isSubset(of: prior), let removed = prior.subtracting(peers).first {
            return try await remove(removed, from: expected)
        }
        try await introduce(expected.id, title: nil, expected: expected, peers: peers)
    }

    func remove(_ peer: UUID, from expected: GroupAudience) async throws {
        guard let member = expected.member(peer) else { throw Failure.invalidSelection }
        try await depart(expected.id, operation: .remove, expected: expected, target: GroupParticipant(member))
    }

    private func introduce(_ id: UUID, title: String?, icon emoji: String? = nil, expected: GroupAudience?, peers: [UUID]) async throws {
        let (account, generations) = try await vault.inspect { state, _ in
            let account = try state.enrolled()
            guard Set(peers).count == peers.count, !peers.contains(account.card.id),
                  expected != nil || peers.count >= 2 else { throw Failure.invalidSelection }
            var generations: [UUID: UUID] = [:]
            for peer in peers {
                guard let contact = state.contacts[peer], contact.trusted(in: id) || contact.belongs(to: expected)
                else { throw Failure.invalidSelection }
                generations[peer] = contact.suspensionGeneration
            }
            return (account, generations)
        }
        let capacity = try await page(account, cursor: nil).capacity
        let pending = try await vault.transaction { state in
            let me = try state.enrolled().card
            guard me == account.card else { throw Pairing.Failure.identityChanged }
            guard peers.count < capacity else { throw Failure.invalidSelection }
            if let expected {
                guard try state.roster(for: id) == expected, state.groups[id]?.creator == me.id,
                      state.groups[id]?.pendingPolicy == nil else { throw Failure.conflict }
            }
            guard let name = title ?? state.groups[id]?.title else { throw Failure.conflict }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let chosen = emoji.map { GroupEmoji(emoji: $0, at: now) }
            let icon = chosen ?? state.groups[id]?.icon
            let revision = (expected?.revision ?? 0) + 1
            var members = [expected?.member(me.id) ?? GroupMember(card: me, period: UUID())]
            var pins: [UUID: Data] = [:]
            for peer in peers {
                guard let contact = state.contacts[peer], contact.card.id == peer, contact.trusted(in: id) || contact.belongs(to: expected),
                      contact.suspensionGeneration == generations[peer] else { throw Pairing.Failure.identityChanged }
                pins[peer] = contact.card.identityKey
                if let old = expected?.member(peer) {
                    guard old.card == contact.card else { throw Pairing.Failure.identityChanged }
                    members.append(old)
                } else {
                    members.append(GroupMember(card: contact.card, period: UUID(), startRevision: revision))
                }
            }
            let roster = GroupAudience(id: id, revision: revision, members: members, policy: expected?.policy ?? .initial)
            let engine = SignalEngine(id: me.id, records: state.records, pins: pins)
            let names = Dictionary(uniqueKeysWithValues: members.compactMap { member -> (UUID, String)? in
                let name = member.id == me.id ? state.username : state.usernames?[member.id]
                return name.flatMap { FriendLink.canCarry($0.name) ? (member.id, $0.name) : nil }
            })
            func introduction(_ target: UUID) -> GroupIntroduction {
                GroupIntroduction(creator: me.id, recipient: target, title: name, roster: roster, icon: icon, names: names)
            }
            var copies: [String: ControlPacket] = [:]
            for peer in peers {
                let packet = try engine.seal(JSONEncoder().encode(introduction(peer)), to: peer, now: now)
                let copy = ControlPacket(packet)
                _ = try copy.validated()
                copies[peer.relayID] = copy
            }
            let request = GroupChange(groupID: id, changeID: UUID(), operation: expected == nil ? .create : .replace,
                                      expectedRevision: revision - 1, expectedPolicy: PolicyStamp(roster.policy),
                                      members: members.map(GroupParticipant.init), copies: copies)
            state.records = try engine.records()
            return try state.queueChange(PendingGroupChange(owner: me, creator: me.id, request: request,
                                                            introduction: introduction(me.id), generations: generations))
        }
        try await submit(pending, account: account)
    }

    func leave(_ id: UUID, expected: GroupAudience? = nil) async throws {
        try await depart(id, operation: .leave, expected: expected)
    }

    func close(_ id: UUID, expected: GroupAudience? = nil) async throws {
        try await depart(id, operation: .close, expected: expected)
    }

    private func depart(_ id: UUID, operation: GroupChange.Operation, expected: GroupAudience? = nil,
                        target: GroupParticipant? = nil) async throws {
        let (account, pending) = try await vault.transaction { state in
            let account = try state.enrolled()
            let roster = try state.roster(for: id)
            guard let group = state.groups[id], (account.card.id == group.creator) == (operation != .leave),
                  target?.id != group.creator
            else { throw Failure.invalidSelection }
            if let expected, roster != expected { throw Failure.conflict }
            let request = GroupChange(groupID: id, changeID: UUID(), operation: operation,
                                      expectedRevision: roster.revision, expectedPolicy: group.stamp,
                                      members: nil, copies: nil, target: target)
            let change = PendingGroupChange(owner: account.card, creator: group.creator, request: request,
                                            introduction: nil, generations: [:])
            return (account, try state.queueChange(change))
        }
        try await submit(pending, account: account)
    }

    // A successful retry returns the original receipt, which may already be stale.
    // Keep our own introduction alongside the retry until a current read commits.
    private func submit(_ change: PendingGroupChange, account: Account) async throws {
        let request = change.request, id = request.groupID
        let valid = try await vault.inspect { state, _ in
            guard try state.enrolled().card == account.card, change.owner == account.card,
                  state.pendingGroupChanges?[id]?.request.changeID == request.changeID else { throw Failure.conflict }
            return change.generations.allSatisfy { peer, generation in
                state.contacts[peer]?.suspensionGeneration == generation && state.contacts[peer]?.changed == false
            }
        }
        guard valid else {
            // An earlier attempt might have committed. Recover it without posting
            // introductions to a peer whose identity was suspended in the interim.
            try await read(id, account: account, resolving: change)
            throw Pairing.Failure.identityChanged
        }
        do {
            let receipt = try await relay.authenticated(account).post(.groupChange, request, as: GroupHead.self)
            guard receipt.groupID == id, receipt.creator == change.creator, receipt.revision == request.expectedRevision + 1,
                  receipt.policy == request.expectedPolicy, receipt.closed == (request.operation == .close),
                  receipt.members == (request.members ?? []) else { throw Relay.Failure.invalidResponse }
        } catch Relay.Failure.status(let status) where [400, 403, 409, 413, 429].contains(status) {
            if status == 403 || status == 409 {
                // The relay remembers only the last 120 changes. A lost
                // acceptance can become a conflict after digest eviction.
                // Keep our copy until the authenticated read commits.
                let current = try await read(id, account: account, resolving: change)
                if let copy = change.introduction, current?.introductionRevision == copy.roster.revision { return }
                throw Failure.conflict
            }
            try await vault.transaction { state in try state.finishChange(change) }
            throw Relay.Failure.status(status)
        }
        let minimum = GroupPage.Summary(groupID: id, revision: request.expectedRevision + 1, policy: request.expectedPolicy)
        try await read(id, account: account, summary: minimum, resolving: change)
    }

    func refresh() async throws {
        let result = try await refreshGroups(reportUnverified: true)
        if let failure = result.failure { throw failure }
    }

    // Only a failed listing invalidates the whole pass. An unsolicited
    // introduction must not stall unrelated groups' verification or delivery.
    // `unplaced` is everyone in the groups that were ignored.
    // `submitting: false` reads the groups and sends none of this phone's waiting changes.
    func refreshGroups(submitting: Bool = true, reportUnverified: Bool = false) async throws
        -> (ready: Set<UUID>, unplaced: Set<UUID>, failure: Error?) {
        let (account, pending) = try await vault.inspect { state, _ in
            (try state.enrolled(), submitting ? Array((state.pendingGroupChanges ?? [:]).values) : [])
        }
        var failure: Error?
        for change in pending {
            try Task.checkCancellation()
            do { try await submit(change, account: account) } catch { failure = failure ?? error }
        }
        var entries: [UUID: GroupPage.Summary] = [:]
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let result = try await page(account, cursor: cursor)
            var last = cursor ?? ""
            for entry in result.entries {
                guard entry.groupID.relayID > last, entry.revision > 0,
                      entry.revision <= PolicyStamp.maximumRevision, entry.policy.valid else {
                    throw Relay.Failure.invalidResponse
                }
                last = entry.groupID.relayID
                entries[entry.groupID] = entry
            }
            guard result.cursor == nil || (!result.entries.isEmpty && result.cursor == last)
            else { throw Relay.Failure.invalidResponse }
            cursor = result.cursor
        } while cursor != nil

        let active = try await vault.transaction { state in
            guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
            let now = Date()
            for id in state.groups.keys { state.groups[id]?.previous.removeAll { $0.expiresAt <= now } }
            return state.groups.filter { $0.value.active }
        }
        // A change can straddle two pages. Missing entries always get an
        // individual authenticated read before local permissions are retired.
        var ready = Set<UUID>(), unplaced = Set<UUID>()
        for id in Set(entries.keys).union(active.keys) {
            try Task.checkCancellation()
            if let entry = entries[id], let group = active[id],
               group.roster.revision == entry.revision, group.pendingPolicy == nil,
               group.stamp == entry.policy {
                ready.insert(id)
                continue
            }
            do {
                if try await read(id, account: account, summary: entries[id]) != nil { ready.insert(id) }
            } catch let group as UnplacedGroup {
                // An unknown creator can list us without our consent. Ignore
                // the invitation during polling and keep connectivity accurate.
                if !reportUnverified, active[id] == nil { unplaced.formUnion(group.members) }
                else { failure = failure ?? Pairing.Failure.notReady }
            } catch { failure = failure ?? error }
        }
        return (ready, unplaced, failure)
    }

    private func page(_ account: Account, cursor: String?) async throws -> GroupPage {
        let request = cursor.map { ["cursor": $0] } ?? [:]
        let page = try await relay.authenticated(account).post(.groupList, request, as: GroupPage.self)
        guard (3...16).contains(page.capacity), page.entries.count <= 25 else { throw Relay.Failure.invalidResponse }
        if cursor == nil {
            try await vault.transaction { state in
                guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
                state.groupCapacity = page.capacity
            }
        }
        return page
    }

    @discardableResult
    private func read(_ id: UUID, account: Account, summary: GroupPage.Summary? = nil,
                      resolving change: PendingGroupChange? = nil) async throws -> GroupSnapshot? {
        let baseline = try await vault.inspect { state, _ in state.groups[id]?.roster }
        let result: GroupSnapshot
        do {
            result = try await relay.authenticated(account).post(.groupRead, ["groupID": id.relayID], as: GroupSnapshot.self)
        } catch Relay.Failure.status(403) {
            // A confirmed creation or replacement always leaves its creator
            // active. Preserve that copy on an inconsistent read.
            if summary != nil, change?.introduction != nil || change?.request.operation == .remove {
                throw Relay.Failure.invalidResponse
            }
            try await vault.transaction { state in
                guard try state.enrolled().card == account.card,
                      state.groups[id]?.roster == baseline else { throw Failure.conflict }
                if let change { try state.finishChange(change) }
                state.groups[id]?.archive()
                // No reaction comes from it any more.
                let chat = ConversationID.group(id).rowKey()
                state.reactionChats = state.reactionChats?.filter { $0.value != chat }
                state.typedText?[chat] = nil
            }
            return nil
        }
        guard result.head.groupID == id, result.head.revision >= (summary?.revision ?? 0),
              result.head.policy >= (summary?.policy ?? PolicyStamp(.initial)) else { throw Relay.Failure.invalidResponse }
        if summary != nil, let change, let target = change.request.target {
            guard !result.head.members.contains(target) else { throw Relay.Failure.invalidResponse }
        } else if summary != nil, let change, change.introduction == nil {
            // A noncreator may have been added back since leaving. Only a
            // subsequent period can justify an active snapshot in that case.
            guard change.request.operation == .leave,
                  let current = result.head.members.first(where: { $0.id == account.card.id }),
                  current.startRevision > change.request.expectedRevision + 1 else { throw Relay.Failure.invalidResponse }
        }
        let accepted = try await vault.transaction { state in
            guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
            var next = state
            if let change { try next.finishChange(change) }
            do {
                let trusted = try next.apply(result, me: account.card, ownCopy: change?.introduction)
                state = next
                return trusted
            } catch let warning as GroupIdentityWarning {
                state.suspend(warning.peer)
                return false
            } catch Pairing.Failure.notReady {
                throw UnplacedGroup(members: result.head.members.map(\.id))
            }
        }
        if !accepted { throw Pairing.Failure.identityChanged }
        return result
    }
}

/// This phone doesn't trust whoever made the group.
private struct UnplacedGroup: Error { let members: [UUID] }

private extension Contact {
    /// Only a friend can be added. Someone who is in the group already stays, whatever became of the friendship.
    func belongs(to group: GroupAudience?) -> Bool { !changed && group?.member(card.id)?.card == card }
}

private extension LocalState {
    mutating func queueChange(_ change: PendingGroupChange) throws -> PendingGroupChange {
        let id = change.request.groupID
        guard pendingGroupChanges?[id] == nil else { throw GroupService.Failure.conflict }
        if pendingGroupChanges == nil { pendingGroupChanges = [:] }
        pendingGroupChanges?[id] = change
        return change
    }

    mutating func finishChange(_ change: PendingGroupChange) throws {
        let id = change.request.groupID
        guard try enrolled().card == change.owner,
              pendingGroupChanges?[id]?.request.changeID == change.request.changeID else {
            throw GroupService.Failure.conflict
        }
        pendingGroupChanges?[id] = nil
    }
}
