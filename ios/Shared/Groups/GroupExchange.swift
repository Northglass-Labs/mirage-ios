import Foundation
import SignalKit

extension GroupAudience {
    func recipients(excluding owner: UUID) -> [GroupMember] {
        members.filter { $0.id != owner }.sorted { $0.id.relayID < $1.id.relayID }
    }
}

extension Exchange {
    func sendGroup(_ content: GroupContent, expected: GroupAudience, access: ViewingAccess? = nil) async throws -> UUID {
        let localID = UUID(), message = UUID()
        if case let .photo(photo, _, _) = content {
            try PhotoCodec.verifyDigest(photo.ciphertext, expected: photo.digest)
        }
        return try await vault.transaction(staging: content.ciphertext, id: localID) { state in
            guard access?.isValid != false else { throw GroupService.Failure.conflict }
            try state.queueGroup(content, expected: expected, message: message, localID: localID,
                                 issuedAt: Int64(Date().timeIntervalSince1970 * 1000))
            return message
        }
    }

    func uploadGroups(account: Account, clock: SyncTime, ready: Set<UUID>) async throws {
        let queue = try await vault.inspect { state, _ in
            state.groupOutbox.values.sorted { $0.batch.expiresAt < $1.batch.expiresAt }.map(\.batch.messageID)
        }
        let client = relay.authenticated(account)
        var failure: Error?
        for id in queue {
            try Task.checkCancellation()
            do {
                guard let send = try await vault.transaction({ state in
                    try state.prepareGroupSend(id, owner: account.card, now: clock.milliseconds, ready: ready)
                }) else { continue }
                if send.deadline == nil {
                    try await admit(send, client: client, account: account, clock: clock)
                }
                guard send.timer == nil else { continue }
                for entry in send.batch.entries where send.progress.recipients[entry.recipient.id] == .queued {
                    try Task.checkCancellation()
                    do {
                        try await uploadGroup(id, peer: entry.recipient.id, client: client, account: account, clock: clock)
                    } catch { failure = failure ?? error }
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func admit(_ send: GroupSend, client: Relay, account: Account, clock: SyncTime) async throws {
        let batch = send.batch
        let outcome: GroupSend.Admission
        do {
            if let policy = send.timer {
                let request = TimerChange(batch: batch, policy: policy, copies: send.packets)
                let winner = try await client.post(.groupTimer, request, as: PolicyStamp.self)
                guard winner.valid, winner.revision == policy.revision, winner >= policy,
                      send.members.contains(where: { $0.id.relayID == winner.author })
                else { throw Relay.Failure.invalidResponse }
                outcome = .setting
            } else {
                let result = try await client.post(.groupAdmit, batch, as: GroupAdmission.self)
                guard result.messageID == batch.messageID, result.deadline <= batch.expiresAt,
                      result.deadline >= batch.expiresAt - 300_000 else { throw Relay.Failure.invalidResponse }
                outcome = .admitted(result.deadline)
            }
        } catch {
            try await failed(batch.messageID, peer: nil, error: error, account: account, clock: clock)
            return
        }
        try await vault.transaction { state in
            guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
            state.groupOutbox[batch.messageID]?.admission = outcome
        }
    }

    private func uploadGroup(_ message: UUID, peer: UUID, client: Relay, account: Account, clock: SyncTime) async throws {
        guard let request = try await vault.transaction({ state, vault in
            try state.groupUpload(message, peer: peer, owner: account.card, now: clock.milliseconds, vault: vault)
        }) else { return }
        do {
            _ = try await client.post(.groupSend, request, as: Empty.self)
        } catch {
            try await failed(message, peer: peer, error: error, account: account, clock: clock)
            return
        }
        try await vault.transaction { state in
            guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
            state.finishGroupSend(message, peer: peer, status: .sent)
        }
    }

    private func failed(_ message: UUID, peer: UUID?, error: Error, account: Account, clock: SyncTime) async throws {
        let permanent: Bool
        let quota: Bool
        if case Relay.Failure.status(let code) = error {
            permanent = [400, 401, 403, 409, 413].contains(code)
            quota = code == 429
        } else {
            permanent = false
            quota = false
        }
        try await vault.transaction { state in
            guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
            if permanent {
                state.finishGroupSend(message, peer: peer, status: .failed, review: peer == nil)
            } else {
                state.groupOutbox[message]?.backOff(peer: peer, quota: quota, now: clock.milliseconds)
            }
        }
        // One member's full inbox says nothing about the connection. The admission is about this account.
        if permanent || (quota && peer != nil) { return }
        throw error
    }
}

extension LocalState {
    mutating func queueGroup(_ content: GroupContent, expected: GroupAudience, message: UUID,
                             localID: UUID, issuedAt: Int64) throws {
        let me = try enrolled().card
        let id = expected.id
        let expiry = issuedAt + Snap.lifetimeMilliseconds
        let timer: ChatPolicy?
        let base: PolicyStamp?
        let event: ChatItem.Content
        let localPhoto: Snap?
        let attachmentID = UUID()

        func snap(_ image: SealedPhoto, to recipient: UUID, seconds: Int?, retention: Retention,
                  token: UUID? = nil) throws -> Snap {
            try Snap(senderID: me.id, recipientID: recipient, issuedAt: issuedAt, digest: image.digest,
                     key: image.key, seconds: seconds, retention: retention, messageID: message,
                     attachmentID: attachmentID, policy: retention == .saved ? expected.policy : nil,
                     groupID: id, openToken: token)
        }

        switch content {
        case let .timer(duration):
            let choice = try timerAudience(for: id, now: issuedAt)
            let stamp = choice.expectedPolicy
            guard choice.audience == expected, groups[id]?.proposedPolicy == nil,
                  stamp.revision < PolicyStamp.maximumRevision else { throw GroupService.Failure.conflict }
            base = stamp
            timer = ChatPolicy(duration: duration, revision: stamp.revision + 1, author: me.id)
            event = .setting
            localPhoto = nil
        case let .text(body, _):
            guard ChatPacket.isValidText(body) else { throw ChatPacket.Failure.invalidText }
            guard try audience(for: id, now: issuedAt) == expected else { throw GroupService.Failure.conflict }
            base = PolicyStamp(expected.policy)
            timer = nil
            event = .text(body)
            localPhoto = nil
        case let .photo(image, seconds, retention):
            guard try audience(for: id, now: issuedAt) == expected else { throw GroupService.Failure.conflict }
            base = retention == .saved ? PolicyStamp(expected.policy) : nil
            timer = nil
            event = .photo(retention: retention, seconds: seconds)
            localPhoto = try snap(image, to: me.id, seconds: seconds, retention: retention)
        }
        guard let sender = expected.member(me.id), sender.card == me else { throw Pairing.Failure.identityChanged }
        let peers = expected.recipients(excluding: me.id)
        let pins = Dictionary(uniqueKeysWithValues: peers.map { ($0.id, $0.card.identityKey) })
        let engine = SignalEngine(id: me.id, records: records, pins: pins)
        var entries: [GroupEntry] = []
        var copies: [String: ControlPacket] = [:]
        var generations: [UUID: UUID] = [:]
        var targets: [UUID: OpenTarget] = [:]
        func context(for recipient: GroupMember) -> GroupMessageContext {
            GroupMessageContext(groupID: id, revision: expected.revision, messageID: message,
                                sender: sender, owner: recipient)
        }
        for target in peers {
            let delivery = UUID(), peer = target.id
            generations[peer] = contacts[peer]?.suspensionGeneration
            let bytes: Data
            if let timer, let base {
                let proof = GroupProof(groupID: id, sender: sender, recipient: target)
                let update = GroupTimerPacket(proof: proof, revision: expected.revision, messageID: message,
                                              deliveryID: delivery, expiresAt: expiry, expectedPolicy: base, policy: timer)
                bytes = try JSONEncoder().encode(update)
            } else {
                let payload: GroupPacket.Payload
                var reply: ItemReference?
                switch content {
                case let .text(body, answered):
                    payload = .text(body, expected.policy)
                    reply = answered
                case let .photo(image, seconds, retention):
                    guard let generation = generations[peer] else { throw Pairing.Failure.identityChanged }
                    let token = UUID()
                    targets[peer] = OpenTarget(token: token, generation: generation, period: target.period)
                    payload = .photo(try snap(image, to: peer, seconds: seconds, retention: retention, token: token))
                case .timer: throw ChatPacket.Failure.invalidPolicy
                }
                bytes = try JSONEncoder().encode(GroupPacket(version: 1, context: context(for: target),
                                                             deliveryID: delivery, issuedAt: issuedAt,
                                                             expiresAt: expiry, payload: payload, reply: reply,
                                                             icon: groups[id]?.icon, name: username))
            }
            let copy = try ControlPacket(engine.seal(bytes, to: peer, now: issuedAt))
            guard (1...65_536).contains(copy.packet.count) else { throw Relay.Failure.status(413) }
            if timer != nil { _ = try copy.validated() }
            let envelope = copy.delivery(to: peer, id: delivery, expiresAt: expiry,
                                         attachment: localPhoto?.attachmentID, bytes: content.ciphertext)
            copies[peer.relayID] = copy
            entries.append(GroupEntry(recipient: GroupParticipant(target), deliveryID: delivery,
                                      digest: try envelope.digest(sender: me.id)))
        }
        let batch: GroupBatch
        if peers.isEmpty, let timer, let base {
            batch = try prepareTimerReset(timer.duration, expected: expected, stamp: base, messageID: message,
                                          expiresAt: expiry, now: issuedAt).batch
        } else {
            if let timer { groups[id]?.proposedPolicy = timer }
            batch = GroupBatch(groupID: id, revision: expected.revision, sender: GroupParticipant(sender),
                               messageID: message, expiresAt: expiry, expectedPolicy: base,
                               verificationPeer: nil, entries: entries)
            records = try engine.records()
        }
        let progress = GroupProgress(recipients: Dictionary(uniqueKeysWithValues: peers.map { ($0.id, .queued) }))
        groupOutbox[message] = GroupSend(batch: batch, members: expected.members, generations: generations,
                                        localID: localID, attachmentID: localPhoto?.attachmentID,
                                        packets: copies, timer: timer.map(PolicyStamp.init), progress: progress)
        recordGroup(event, context: context(for: sender), id: localID, issuedAt: issuedAt,
                    policy: timer ?? (base == nil ? nil : expected.policy), photo: localPhoto, progress: progress)
        if !targets.isEmpty { history[localID]?.openTargets = targets }
        if case .text(_, let reply) = content {
            history[localID]?.reply = reply
            keepTyped(nil, in: .group(id)) // As for one friend.
        }
    }
}
