import Foundation

struct GroupProgress: Codable, Equatable, Sendable {
    var recipients: [UUID: SendStatus]
    var requiresReview = false

    var sent: Int { recipients.values.count { $0 == .sent } }
    var queued: Int { recipients.values.count { $0 == .queued } }
    var failed: Int { recipients.values.count { $0 == .failed } }

    var status: SendStatus {
        if failed > 0 { return .failed }
        if queued == 0 { return .sent }
        return sent == 0 ? .queued : .partial
    }

    mutating func finish(_ peer: UUID?, status: SendStatus, review: Bool = false) {
        for (recipient, current) in recipients where current == .queued && (peer == nil || peer == recipient) {
            recipients[recipient] = status
        }
        requiresReview = requiresReview || review
    }
}

// Persist the manifest before the first network request. Only ciphertext is
// needed to retry. In particular, no temporary-photo descriptor lives here.
struct GroupSend: Codable, Equatable, Sendable {
    enum Admission: Codable, Equatable, Sendable {
        case queued
        case uncertain
        case admitted(Int64)
        case setting
    }

    let batch: GroupBatch
    let members: [GroupMember]
    let generations: [UUID: UUID]
    let localID: UUID
    let attachmentID: UUID?
    let packets: [String: ControlPacket]
    let timer: PolicyStamp?
    var progress: GroupProgress
    var admission = Admission.queued
    var retryAt: [UUID: Int64] = [:]
    var attempts: [UUID: Int] = [:]

    var assetID: UUID? { attachmentID == nil ? nil : localID }
    var deadline: Int64? {
        if case let .admitted(end) = admission { return end }
        return nil
    }

    mutating func backOff(peer: UUID?, quota: Bool, now: Int64) {
        // Sender's slot controls manifest retries. Each recipient has an
        // independent delay so a full inbox doesn't stall the rest.
        let key = peer ?? batch.sender.id
        let attempt = min(8, attempts[key] ?? 0)
        attempts[key] = attempt + 1
        retryAt[key] = now + min(300_000, (quota ? 60_000 : 2_000) << attempt)
        if peer == nil, quota { admission = .queued }
    }

    func trusted(_ peer: GroupMember, in state: LocalState) -> Bool {
        guard let contact = state.contacts[peer.id] else { return false }
        return !contact.changed && contact.card == peer.card && contact.suspensionGeneration == generations[peer.id]
    }
}

extension LocalState {
    mutating func prepareGroupSend(_ message: UUID, owner: Card, now: Int64, ready: Set<UUID>) throws -> GroupSend? {
        guard let send = groupOutbox[message] else { return nil }
        let batch = send.batch, id = batch.groupID
        guard try enrolled().card == owner, batch.sender.id == owner.id,
              send.members.first(where: { $0.id == owner.id })?.card == owner else {
            throw Pairing.Failure.identityChanged
        }
        guard let group = groups[id] else { return nil }
        let reconciled = ready.contains(id) || !group.active
        if send.timer != nil, reconciled, resolveGroupTimer(send, group: group, now: now) { return nil }
        guard (send.deadline ?? batch.expiresAt) > now else {
            // Keep a lost timer proposal until an authenticated read can
            // distinguish a committed setting from an expired submission.
            if send.timer == nil { finishGroupSend(message, peer: nil, status: .failed) }
            return nil
        }
        guard reconciled, pendingGroupChanges?[id] == nil else { return nil }
        if send.deadline != nil { return send }
        // Admission covers the whole audience, including timer copies.
        guard !batch.entries.contains(where: { awaitsFriendConfirmation($0.recipient.id) }) else { return nil }
        guard send.members.allSatisfy({ $0.id == owner.id || send.trusted($0, in: self) }) else {
            finishGroupSend(message, peer: nil, status: .failed, review: true)
            return nil
        }
        switch send.admission {
        case .queued:
            guard group.active, group.roster.revision == batch.revision, group.roster.members == send.members else {
                finishGroupSend(message, peer: nil, status: .failed, review: true)
                return nil
            }
            if let policy = send.timer {
                // Concurrent authors may compete for the same next revision.
                // The relay checks the base stamp of the competing proposal.
                guard group.stamp == batch.expectedPolicy ||
                        (policy.revision == group.stamp.revision && policy.author != group.stamp.author) else {
                    finishGroupSend(message, peer: nil, status: .failed, review: true)
                    return nil
                }
                guard (try? timerAudience(for: id, now: now)) != nil else { return nil }
            } else {
                if let base = batch.expectedPolicy, base != group.stamp {
                    finishGroupSend(message, peer: nil, status: .failed, review: true)
                    return nil
                }
                guard (try? audience(for: id, now: now)) != nil else { return nil }
            }
        case .uncertain:
            // Retrying the original immutable POST is the only way to learn
            // whether admission preceded a racing change or removal.
            break
        case .setting, .admitted: return nil
        }
        guard VideoRetry.isOver(send.retryAt[owner.id, default: 0], at: now) else { return nil }
        groupOutbox[message]?.admission = .uncertain
        return send
    }

    mutating func groupUpload(_ message: UUID, peer: UUID, owner: Card, now: Int64,
                              vault: isolated Vault) throws -> GroupUpload? {
        guard try enrolled().card == owner else { throw Pairing.Failure.identityChanged }
        guard let send = groupOutbox[message], let deadline = send.deadline, send.batch.sender.id == owner.id,
              send.progress.recipients[peer] == .queued,
              VideoRetry.isOver(send.retryAt[peer, default: 0], at: now),
              let target = send.members.first(where: { $0.id == peer }),
              let entry = send.batch.entries.first(where: { $0.recipient == GroupParticipant(target) }),
              let packet = send.packets[peer.relayID] else { return nil }
        guard deadline > now, send.trusted(target, in: self) else {
            finishGroupSend(message, peer: peer, status: .failed)
            return nil
        }
        guard !awaitsFriendConfirmation(peer) else { return nil }
        let bytes = try send.assetID.map { try vault.read($0) }
        var envelope = packet.delivery(to: peer, id: entry.deliveryID, expiresAt: send.batch.expiresAt,
                                       attachment: send.attachmentID, bytes: bytes)
        guard try envelope.digest(sender: owner.id) == entry.digest else {
            finishGroupSend(message, peer: peer, status: .failed)
            return nil
        }
        envelope.alert = true
        return GroupUpload(groupID: send.batch.groupID, messageID: message, delivery: envelope)
    }

    mutating func reconcileGroupTimers(ready: Set<UUID>, now: Int64) {
        for send in groupOutbox.values where send.timer != nil {
            let id = send.batch.groupID
            guard let group = groups[id], !group.active || ready.contains(id) else { continue }
            _ = resolveGroupTimer(send, group: group, now: now)
        }
    }

    private mutating func resolveGroupTimer(_ send: GroupSend, group: GroupState, now: Int64) -> Bool {
        guard let timer = send.timer else { return false }
        let message = send.batch.messageID
        if group.stamp == timer, group.roster.policy == group.proposedPolicy {
            finishGroupSend(message, peer: nil, status: .sent)
        } else if case .setting = send.admission, group.stamp >= timer || !group.active {
            finishGroupSend(message, peer: nil, status: .failed)
        } else if send.batch.expiresAt <= now {
            finishGroupSend(message, peer: nil, status: .failed)
        } else { return false }
        return true
    }

    mutating func finishGroupSend(_ message: UUID, peer: UUID?, status: SendStatus, review: Bool = false) {
        guard var send = groupOutbox[message] else { return }
        let id = send.batch.groupID
        send.progress.finish(peer, status: status, review: review)
        if history[send.localID]?.group?.messageID == message {
            history[send.localID]?.status = send.progress.recipients.isEmpty ? status : send.progress.status
            history[send.localID]?.progress = send.progress
        }
        if send.progress.queued > 0 {
            groupOutbox[message] = send
            return
        }
        groupOutbox[message] = nil
        if let timer = send.timer, groups[id]?.proposedPolicy.map(PolicyStamp.init) == timer {
            groups[id]?.proposedPolicy = nil
        }
        if let asset = send.assetID { releaseIfUnused(asset) }
    }
}
