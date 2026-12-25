import Foundation
import SignalKit

struct GroupIdentityWarning: Error {
    let peer: UUID
}

extension GroupState {
    mutating func remember() {
        guard active else { return }
        previous.append(PreviousRoster(roster: roster, proofs: proofs, expiresAt: Date() + 86_400))
    }

    mutating func archive() {
        remember()
        active = false
        proofs = []
        pendingConfirmations = []
    }

    mutating func reconcile(_ audience: GroupAudience) {
        if roster.revision != audience.revision { remember() }
        active = true
        roster = audience
        proofs = proofs.filter {
            audience.member($0.sender.id) == $0.sender && audience.member($0.recipient.id) == $0.recipient
        }
        // Still-continuous pairs renew their unsent packet at the next upload.
        pendingConfirmations.removeAll { !proofs.contains($0.confirmation.proof) }
    }
}

extension LocalState {
    // A timer key warning still commits the authenticated introduction and
    // roster. An introduction key warning rejects the whole membership read.
    mutating func apply(_ snapshot: GroupSnapshot, me: Card, ownCopy: GroupIntroduction?) throws -> Bool {
        let head = snapshot.head, id = head.groupID, creator = head.creator
        let old = groups[id]
        guard !head.closed, head.revision <= PolicyStamp.maximumRevision, head.policy.valid,
              snapshot.introductionRevision > 0, snapshot.introductionRevision <= head.revision,
              head.revision >= (old?.roster.revision ?? 0), head.policy.canFollow(old?.stamp ?? PolicyStamp(.initial)),
              old == nil || (old?.creator == creator && old?.roster.member(me.id)?.card == me) else {
            throw Relay.Failure.invalidResponse
        }

        let introduction: GroupIntroduction
        let packetID: Data?
        let fresh: Bool
        if creator == me.id {
            guard snapshot.copies.isEmpty,
                  let copy = [ownCopy, old?.introduction].compactMap({ $0 }).first(where: {
                      $0.roster.revision == snapshot.introductionRevision
                  }) else { throw Relay.Failure.invalidResponse }
            introduction = copy
            packetID = nil
            fresh = false
        } else {
            guard let contact = contacts[creator], contact.trusted(in: id), contact.card.id == creator,
                  snapshot.copies.count == 1, let copy = snapshot.copies[me.id.relayID]
            else { throw Pairing.Failure.notReady }
            packetID = copy.identifier
            if let cached = old?.introduction, old?.introductionPacketID == packetID {
                introduction = cached
                fresh = false
            } else {
                guard snapshot.introductionRevision > (old?.roster.revision ?? 0) else { throw Relay.Failure.invalidResponse }
                let packet = try copy.validated()
                guard try checkIdentity(packet, from: creator) else { throw GroupIdentityWarning(peer: creator) }
                let engine = SignalEngine(id: me.id, records: records, pins: [creator: contact.card.identityKey])
                let bytes = try engine.open(packet, from: creator)
                introduction = try JSONDecoder().decode(GroupIntroduction.self, from: bytes)
                records = try engine.records()
                fresh = true
            }
            guard introduction.roster.member(creator)?.card == contact.card else { throw Pairing.Failure.identityChanged }
        }

        let audience = try snapshot.validate(introduction, me: me, old: old)
        if fresh {
            let engine = SignalEngine(id: me.id, records: records, pins: [:])
            for member in introduction.roster.members where member.id != me.id && member.id != creator {
                _ = try engine.fingerprint(for: member.id, key: member.card.identityKey)
                // Someone known by another key stays as they are, and can't be reached in this group.
                if audience.member(member.id) != nil { observe(member.card) }
            }
        }
        var group = groups[id] ?? GroupState(title: introduction.title, creator: creator, roster: audience)
        let previousPolicy = group.roster.policy
        group.reconcile(audience)
        group.introduction = introduction
        group.introductionPacketID = packetID
        group.icon = GroupEmoji.newer(introduction.icon, than: group.icon, now: Int64(Date().timeIntervalSince1970 * 1000))
        do {
            try applyTimer(snapshot, to: &group, previousPolicy: previousPolicy, me: me)
        } catch let warning as GroupIdentityWarning {
            // checkIdentity suspended this peer while the incoming roster was
            // still local. Strip their proofs from the reconciled copy too.
            groups[id] = group
            clearGroupTrust(for: warning.peer)
            return false
        }
        if head.policy == PolicyStamp(previousPolicy), group.roster.policy != previousPolicy {
            throw Relay.Failure.invalidResponse
        }
        groups[id] = group
        if fresh {
            for (person, name) in introduction.names ?? [:] where audience.member(person) != nil {
                adopt(hearsay: name, for: person)
            }
            let known = Set(old?.roster.members.map(\.id) ?? [])
            tellUsername(to: audience.members.map(\.id).filter { !known.contains($0) && contacts[$0]?.isFriend != true })
        }
        return true
    }

    private mutating func applyTimer(_ snapshot: GroupSnapshot, to group: inout GroupState,
                                     previousPolicy: ChatPolicy, me: Card) throws {
        let head = snapshot.head
        let base = group.roster.policy
        group.pendingPolicy = nil
        guard let setting = snapshot.timer else {
            group.appliedTimer = nil
            if head.policy == PolicyStamp(base) { return }
            // Authors get no copy of their own setting. A lost response must
            // leave the sealed proposal available until the winning read.
            guard head.policy.author == me.id.relayID,
                  let local = [group.proposedPolicy, previousPolicy].compactMap({ $0 }).first(where: {
                      PolicyStamp($0) == head.policy
                  }) else { throw Relay.Failure.invalidResponse }
            group.roster.policy = local
            return
        }
        let receipt = setting.group, peer = receipt.sender.id
        let packet = try setting.copy.validated()
        let delivery = setting.copy.delivery(to: me.id, id: receipt.deliveryID, expiresAt: receipt.expiresAt)
        guard receipt.groupID == head.groupID, receipt.verificationPeer == nil,
              receipt.revision >= snapshot.introductionRevision, receipt.revision <= head.revision,
              receipt.expiresAt >= Snap.lifetimeMilliseconds,
              let expected = receipt.expectedPolicy, expected.valid, expected >= PolicyStamp(base),
              head.policy.revision == expected.revision + 1, head.policy.author == peer.relayID,
              peer != me.id, let sender = group.introduction?.roster.member(peer),
              let recipient = group.roster.member(me.id),
              receipt.sender == GroupParticipant(sender), receipt.recipient == GroupParticipant(recipient),
              receipt.revision < head.revision || group.roster.member(peer) == sender,
              try delivery.digest(sender: peer) == receipt.digest else { throw Relay.Failure.invalidResponse }

        if group.appliedTimer == receipt, head.policy == PolicyStamp(previousPolicy) {
            group.roster.policy = previousPolicy
            return
        }
        let proof = GroupProof(groupID: head.groupID, sender: sender, recipient: recipient)
        // The validated head supplies the stamp for membership changes even
        // when a member's key changed or the setting used a discarded session.
        // Keep content paused and discard any speculative Signal changes.
        if PolicyStamp(previousPolicy) > PolicyStamp(base) { group.roster.policy = previousPolicy }
        group.pendingPolicy = head.policy
        guard let contact = contacts[peer], contact.card == sender.card, !contact.changed,
              let trusted = try? checkIdentity(packet, from: peer) else { return }
        guard trusted else { throw GroupIdentityWarning(peer: peer) }
        let engine = SignalEngine(id: me.id, records: records, pins: [peer: sender.card.identityKey])
        guard let bytes = try? engine.open(packet, from: peer),
              let update = try? JSONDecoder().decode(GroupTimerPacket.self, from: bytes),
              update.proof == proof, update.revision == receipt.revision, update.messageID == receipt.messageID,
              update.deliveryID == receipt.deliveryID, update.expiresAt == receipt.expiresAt,
              update.expectedPolicy == expected, PolicyStamp(update.policy) == head.policy,
              head.policy != PolicyStamp(previousPolicy) || update.policy == previousPolicy
        else { return }
        records = try engine.records()
        group.pendingPolicy = nil
        group.appliedTimer = receipt
        group.roster.policy = update.policy
        let context = GroupMessageContext(groupID: head.groupID, revision: receipt.revision,
                                          messageID: receipt.messageID, sender: sender, owner: recipient)
        recordGroup(.setting, context: context, id: UUID(), issuedAt: receipt.expiresAt - Snap.lifetimeMilliseconds,
                    policy: update.policy, verifiedSender: contact)
    }
}

private extension GroupSnapshot {
    func validate(_ introduction: GroupIntroduction, me: Card, old: GroupState?) throws -> GroupAudience {
        let roster = introduction.roster, members = roster.members
        guard introduction.creator == head.creator, introduction.recipient == me.id,
              GroupService.validTitle(introduction.title), old == nil || old?.title == introduction.title,
              roster.id == head.groupID, roster.revision == introductionRevision,
              roster.member(me.id)?.card == me, roster.member(head.creator)?.startRevision == 1,
              roster.unavailablePolicy == nil, PolicyStamp(roster.policy).valid,
              roster.policy.revision > 0 || roster.policy == .initial,
              introductionRevision > 1 || roster.policy == .initial,
              PolicyStamp(roster.policy) <= head.policy,
              (1...16).contains(members.count), introductionRevision > 1 || members.count >= 3,
              Set(members.map(\.id)).count == members.count, Set(members.map(\.period)).count == members.count,
              Set(members.map(\.card.identityKey)).count == members.count,
              members.allSatisfy({ $0.startRevision > 0 && $0.startRevision <= introductionRevision
                  && $0.period.uuid.6 >> 4 == 4 && $0.period.uuid.8 >> 6 == 2 }),
              Set(head.members.map(\.id)).count == head.members.count,
              head.members.count <= members.count,
              head.revision - introductionRevision == UInt64(members.count - head.members.count)
        else { throw Relay.Failure.invalidResponse }
        let live = members.filter { head.members.contains(GroupParticipant($0)) }
        guard live.count == head.members.count, live.contains(where: { $0.id == head.creator }),
              let selfMember = live.first(where: { $0.id == me.id }) else { throw Relay.Failure.invalidResponse }
        if let old {
            let known = old.roster
            // No return to an archived period, reintroduction of a departed
            // period or silent edits to the membership at a known revision.
            guard old.active || selfMember.startRevision > known.revision,
                  known.revision != head.revision || known.members == live,
                  live.allSatisfy({ $0.startRevision > known.revision || known.member($0.id) == $0 }),
                  introductionRevision <= known.revision || PolicyStamp(roster.policy) >= old.stamp
            else { throw Relay.Failure.invalidResponse }
        }
        return GroupAudience(id: roster.id, revision: head.revision, members: live, policy: roster.policy)
    }
}
