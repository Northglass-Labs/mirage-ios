import Foundation
import SignalKit
import Synchronization

// Each party confirms independently. An unrelated roster change doesn't undo
// a check, but replacing either card or either membership makes it inapplicable.
struct GroupProof: Codable, Hashable, Sendable {
    let groupID: UUID
    let sender: GroupMember
    let recipient: GroupMember

    var reversed: Self { Self(groupID: groupID, sender: recipient, recipient: sender) }
}

extension GroupReceipt {
    func proof(from peer: Card, to me: Card) -> GroupProof? {
        guard sender.id == peer.id, recipient.id == me.id, peer.id != me.id else { return nil }
        return GroupProof(groupID: groupID,
                          sender: GroupMember(card: peer, period: sender.period, startRevision: sender.startRevision),
                          recipient: GroupMember(card: me, period: recipient.period, startRevision: recipient.startRevision))
    }
}

extension GroupState {
    // Only for authenticated inbox admissions. A removal can leave this phone
    // without a final head. The receipt can bridge a skipped revision, but
    // never a known departure, a different period or an expired archive.
    func archivedIndex(for proof: GroupProof, revision: UInt64, now: Int64) -> Int? {
        guard proof.groupID == roster.id, revision <= PolicyStamp.maximumRevision,
              revision >= max(proof.sender.startRevision, proof.recipient.startRevision) else { return nil }
        func contradicts(_ later: GroupAudience) -> Bool {
            if later.revision <= revision { return true }
            return [proof.sender, proof.recipient].contains { member in
                guard let other = later.member(member.id) else { return false }
                return other != member && other.startRevision <= revision
            }
        }
        if active && contradicts(roster) { return nil }
        for index in previous.indices.reversed() {
            let old = previous[index]
            if old.roster.id == proof.groupID, old.roster.member(proof.sender.id) == proof.sender,
               old.roster.member(proof.recipient.id) == proof.recipient {
                return old.expiresAt.timeIntervalSince1970 * 1000 > Double(now) ? index : nil
            }
            if contradicts(old.roster) { return nil }
        }
        return nil
    }
}

struct GroupConfirmation: Codable, Equatable, Sendable {
    let proof: GroupProof
    let revision: UInt64
    let messageID: UUID
    let deliveryID: UUID
    let expiresAt: Int64
}

struct PendingGroupConfirmation: Codable, Equatable, Sendable {
    let confirmation: GroupConfirmation
    let packet: Packet
    /// Set when their inbox was full.
    var retry: VideoRetry?
}

// Timer controls share the routing fields. Require an explicit confirmation
// inside Signal so decoding a different control can't grant verification.
struct VerificationPacket: Codable {
    let verification: GroupConfirmation
}

extension LocalState {
    // Management and verification need the authenticated roster even while
    // messaging is blocked. Use audience(for:) to authorize a content send.
    func roster(for id: UUID) throws -> GroupAudience {
        let me = try enrolled().card
        guard let group = groups[id], group.active, group.roster.id == id,
              group.roster.member(me.id)?.card == me,
              group.roster.member(group.creator) != nil else { throw Pairing.Failure.notReady }
        let members = group.roster.members
        guard Set(members.map(\.id)).count == members.count,
              Set(members.map(\.period)).count == members.count,
              members.allSatisfy({ $0.startRevision > 0 && $0.startRevision <= group.roster.revision })
        else { throw Pairing.Failure.notReady }
        var reviewed = group.roster
        reviewed.unavailablePolicy = group.pendingPolicy
        return reviewed
    }

    func groupProof(for card: Card, in group: UUID) throws -> GroupProof {
        let roster = try roster(for: group)
        let me = try enrolled().card
        guard card.id != me.id, contacts[card.id]?.card == card,
              let sender = roster.member(me.id), let recipient = roster.member(card.id),
              recipient.card == card else { throw Pairing.Failure.identityChanged }
        return GroupProof(groupID: group, sender: sender, recipient: recipient)
    }

    /// In a group its creator vouches for everyone: their introduction, sealed for this phone, named each
    /// member with the key that has to match. Comparing safety numbers rules out a dishonest creator.
    func canMessage(_ peer: UUID, in thread: ConversationID) -> Bool {
        guard let contact = contacts[peer], contact.card.id == peer, !contact.changed else { return false }
        switch thread {
        case .direct(let id):
            return peer == id && contact.canSend
        case .group(let id):
            return (try? groupProof(for: contact.card, in: id)) != nil
        }
    }

    /// Members this phone trusts but can't write to, as it never has, or as they haven't answered for too long.
    func strangers(in ready: Set<UUID>, now: Int64) -> [Card] {
        guard let me = account?.card.id else { return [] }
        let cards = ready.flatMap { id in
            (groups[id]?.roster.members ?? []).map(\.card).filter { $0.id != me && canMessage($0.id, in: .group(id)) }
        }
        return Set(cards).filter { !records.canSeal(for: $0.id, now: now) }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Those, and friends who haven't answered for too long. Everything this phone may write to them waits for a new
    /// bundle of theirs.
    fileprivate func unreachable(in ready: Set<UUID>, now: Int64) -> [Card] {
        let friends = contacts.values.filter {
            $0.canSend && records.hasSession(with: $0.card.id) && !records.canSeal(for: $0.card.id, now: now)
        }
        return Set(strangers(in: ready, now: now) + friends.map(\.card)).filter { !records.hasDamagedSession(with: $0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Whether this phone can seal something for them that they will be able to open.
    func reaches(_ peer: UUID, now: Int64) -> Bool {
        records.canSeal(for: peer, now: now) && !awaitsFriendConfirmation(peer)
    }

    /// Whether the owner of this phone compared safety numbers with them. It holds for as long as their key does.
    func compared(with peer: UUID) -> Bool {
        guard let contact = contacts[peer], !contact.changed else { return false }
        // Before Build 10, a comparison in a group counted only there.
        return contact.compared == true || contact.comparedLocally || groups.values.contains { group in
            group.proofs.contains { $0.sender.id == account?.card.id && $0.recipient.card == contact.card }
        }
    }

    /// Whether they said that they compared with this phone.
    func compared(by peer: UUID) -> Bool {
        guard let contact = contacts[peer], !contact.changed else { return false }
        return contact.remoteVerified || groups.values.contains { group in
            group.proofs.contains { $0.recipient.id == account?.card.id && $0.sender.card == contact.card }
        }
    }

    func audience(for id: UUID, now: Int64) throws -> GroupAudience {
        guard groups[id]?.pendingPolicy == nil else { throw Pairing.Failure.notReady }
        return try reachableRoster(for: id, now: now)
    }

    // The author of an unavailable setting may have left. A fresh explicit
    // choice uses the relay stamp without guessing or exposing that duration.
    func timerAudience(for id: UUID, now: Int64) throws -> (audience: GroupAudience, expectedPolicy: PolicyStamp) {
        guard let group = groups[id] else { throw Pairing.Failure.notReady }
        let roster = try reachableRoster(for: id, now: now, allowCreatorReset: group.pendingPolicy != nil)
        if let pending = group.pendingPolicy {
            guard pending.valid, let author = pending.author,
                  !roster.members.contains(where: { $0.id.relayID == author }) else { throw Pairing.Failure.notReady }
        }
        return (roster, group.stamp)
    }

    // Persist the returned request in the same vault transaction as this
    // proposal. Only a read matching our stamp promotes the local duration.
    mutating func prepareTimerReset(_ duration: ChatDuration, expected: GroupAudience, stamp: PolicyStamp,
                                    messageID: UUID, expiresAt: Int64, now: Int64) throws -> TimerChange {
        let id = expected.id
        let current = try timerAudience(for: id, now: now)
        guard current.audience == expected, current.expectedPolicy == stamp,
              expected.members.count == 1, let creator = expected.members.first,
              stamp.revision < PolicyStamp.maximumRevision,
              groups[id]?.proposedPolicy?.revision != stamp.revision + 1 else { throw GroupService.Failure.conflict }
        let policy = ChatPolicy(duration: duration, revision: stamp.revision + 1, author: creator.id)
        let batch = GroupBatch(groupID: id, revision: expected.revision, sender: GroupParticipant(creator),
                               messageID: messageID, expiresAt: expiresAt, expectedPolicy: stamp,
                               verificationPeer: nil, entries: [])
        groups[id]?.proposedPolicy = policy
        return TimerChange(batch: batch, policy: PolicyStamp(policy), copies: [:])
    }

    private func reachableRoster(for id: UUID, now: Int64, allowCreatorReset: Bool = false) throws -> GroupAudience {
        let roster = try roster(for: id)
        let me = try enrolled().card.id
        guard roster.members.count > 1 || (allowCreatorReset && groups[id]?.creator == me),
              pendingGroupChanges?[id] == nil,
              roster.members.allSatisfy({
                  $0.id == me || (canMessage($0.id, in: .group(id)) && records.canSeal(for: $0.id, now: now))
              })
        else { throw Pairing.Failure.notReady }
        return roster
    }

    mutating func queueGroupConfirmation(_ proof: GroupProof, using engine: SignalEngine,
                                         now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws {
        let roster = try roster(for: proof.groupID)
        let confirmation = GroupConfirmation(proof: proof, revision: roster.revision,
                                             messageID: UUID(), deliveryID: UUID(),
                                             expiresAt: now + Snap.lifetimeMilliseconds)
        let payload = VerificationPacket(verification: confirmation)
        let packet = try engine.seal(JSONEncoder().encode(payload), to: proof.recipient.id, now: now)
        records = try engine.records()
        groups[proof.groupID]?.proofs.insert(proof)
        groups[proof.groupID]?.pendingConfirmations.append(.init(confirmation: confirmation, packet: packet))
    }

    // Only verification controls can be renewed. Bind a fresh message to
    // the current revision when the same identities and periods still hold.
    fileprivate mutating func confirmations(in id: UUID, now: Int64) throws -> [PendingGroupConfirmation] {
        guard var group = groups[id], group.active, pendingGroupChanges?[id] == nil else { return [] }
        var renew = Set<GroupProof>()
        group.pendingConfirmations.removeAll { item in
            let old = item.confirmation
            guard old.expiresAt <= now || old.revision != group.roster.revision else { return false }
            renew.insert(old.proof)
            return true
        }
        groups[id] = group
        for proof in renew {
            let peer = proof.recipient.card
            guard group.proofs.contains(proof), contacts[peer.id]?.changed == false,
                  (try? groupProof(for: peer, in: id)) == proof,
                  !group.pendingConfirmations.contains(where: { $0.confirmation.proof == proof }) else { continue }
            let engine = SignalEngine(id: proof.sender.id, records: records, pins: [peer.id: peer.identityKey])
            try queueGroupConfirmation(proof, using: engine, now: now)
        }
        // A phone with an earlier build wants a check for every membership, also for one that began after
        // the comparison. It trusts friends without it.
        for member in group.roster.members {
            let peer = member.card
            guard compared(with: peer.id), contacts[peer.id]?.canSend == false, !takesOffers(peer.id),
                  reaches(peer.id, now: now), let proof = try? groupProof(for: peer, in: id), !group.proofs.contains(proof) else { continue }
            let engine = SignalEngine(id: proof.sender.id, records: records, pins: [peer.id: peer.identityKey])
            try queueGroupConfirmation(proof, using: engine, now: now)
        }
        return groups[id]?.pendingConfirmations ?? []
    }

    // The caller supplies the expected routing fields from an authenticated
    // verification-only receipt. Commit the session only after a complete match.
    mutating func receiveGroupConfirmation(_ packet: Packet, expected: GroupConfirmation, relayExpiry: Int64,
                                           now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> Bool {
        let proof = expected.proof, peer = proof.sender.card
        let me = try enrolled().card
        guard peer.id != me.id, proof.recipient.card == me, contacts[peer.id]?.card == peer,
              contacts[peer.id]?.changed == false,
              let group = groups[proof.groupID], !group.active || expected.revision <= group.roster.revision,
              expected.revision >= max(proof.sender.startRevision, proof.recipient.startRevision),
              expected.expiresAt >= Snap.lifetimeMilliseconds,
              ChatPacket.validWindow(issuedAt: expected.expiresAt - Snap.lifetimeMilliseconds,
                                     expiresAt: expected.expiresAt, relayExpiry: relayExpiry, now: now)
        else { return false }
        let current = (try? groupProof(for: peer, in: proof.groupID)) == proof.reversed
        // Only complete a check we already made during those exact periods.
        let archive = current ? nil : group.archivedIndex(for: proof, revision: expected.revision, now: now)
        guard current || archive.map({ group.previous[$0].proofs.contains(proof.reversed) }) == true,
              try checkIdentity(packet, from: peer.id) else { return false }
        let engine = SignalEngine(id: me.id, records: records, pins: [peer.id: peer.identityKey])
        let bytes = try engine.open(packet, from: peer.id)
        let received = try engine.reading(bytes) { try JSONDecoder().decode(VerificationPacket.self, from: bytes) }
        guard received.verification == expected else { throw MismatchedPacket() }
        records = try engine.records()
        if let archive {
            groups[proof.groupID]?.previous[archive].proofs.insert(proof)
        } else {
            groups[proof.groupID]?.proofs.insert(proof)
        }
        receipts[.delivery(sender: peer.id, id: expected.deliveryID)] = expected.expiresAt
        return true
    }

    mutating func clearGroupTrust(for peer: UUID) {
        for (id, var group) in groups {
            group.proofs = group.proofs.filter { $0.sender.id != peer && $0.recipient.id != peer }
            for index in group.previous.indices {
                group.previous[index].proofs = group.previous[index].proofs.filter {
                    $0.sender.id != peer && $0.recipient.id != peer
                }
            }
            group.pendingConfirmations.removeAll { $0.confirmation.proof.recipient.id == peer }
            groups[id] = group
        }
    }
}

/// People who had no bundle left when this phone needed a new session with them. Their phone may be off for months, and
/// each sync would cost two requests. Only in memory, as asking once more after a launch does no harm.
final class ClaimPauses: Sendable {
    private struct Pause {
        let session: Data, at: Int64
    }
    private let pauses = Mutex<[UUID: Pause]>([:])

    /// For an hour, or until something from them opens, which changes the session. This phone's clock may have gone back
    /// since. Nobody has a pause whom this phone has never reached.
    func holds(_ peer: UUID, _ session: Data?, at now: Int64) -> Bool {
        guard let pause = pauses.withLock({ $0[peer] }) else { return false }
        return pause.session == session && (0..<3_600_000).contains(now - pause.at)
    }

    func begin(_ peer: UUID, _ session: Data?, at now: Int64) {
        pauses.withLock { $0[peer] = session.map { Pause(session: $0, at: now) } }
    }
}

extension GroupService {
    /// Everyone needs a connection to everyone before the first message. If someone's one-time keys have
    /// run out, the next sync tries again. Their phone makes more whenever it is open. The relay may also
    /// refuse more keys of one person for a day, or have some that can't be used. Neither says anything about
    /// the other members. Return the first problem with someone's keys. Friends had a connection once, and need a
    /// new one only after too long without an answer.
    func connect(account: Account, clock: SyncTime, ready: Set<UUID>, pauses: ClaimPauses) async throws -> Error? {
        let client = relay.authenticated(account)
        var problem: Error?
        let people = try await vault.inspect { state, _ in
            state.unreachable(in: ready, now: clock.milliseconds).map { ($0, state.records.sessionDigest(with: $0.id)) }
        }
        for (card, session) in people where !pauses.holds(card.id, session, at: clock.milliseconds) {
            try Task.checkCancellation()
            let bundle: PublicBundle
            do { bundle = try await client.claim(from: card.id) }
            catch Relay.Failure.status(let code) where [404, 409, 429].contains(code) {
                if code == 409 { pauses.begin(card.id, session, at: clock.milliseconds) }
                continue
            }
            catch let error as DecodingError {
                problem = problem ?? error
                continue
            }
            let invalid = try await vault.transaction { state -> Error? in
                let now = clock.milliseconds
                guard state.isCurrentAccount(account), state.unreachable(in: ready, now: now).contains(card) else { return nil }
                do {
                    _ = try state.connect(to: card, with: bundle, now: now)
                    return nil
                } catch { return error }
            }
            problem = problem ?? invalid
        }
        return problem
    }

    func uploadConfirmations(account: Account, clock: SyncTime, ready: Set<UUID>) async throws {
        let queue = try await vault.transaction { state in
            guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
            return try ready.flatMap { try state.confirmations(in: $0, now: clock.milliseconds) }
        }
        let client = relay.authenticated(account)
        var failure: Error?
        for item in queue where item.retry?.isOver(at: clock.milliseconds) != false {
            try Task.checkCancellation()
            let confirmation = item.confirmation, proof = confirmation.proof
            let id = proof.groupID, peer = proof.recipient.id
            let delivery = ControlPacket(item.packet).delivery(to: peer, id: confirmation.deliveryID,
                                                               expiresAt: confirmation.expiresAt)
            let entry = GroupEntry(recipient: GroupParticipant(proof.recipient), deliveryID: confirmation.deliveryID,
                                   digest: try delivery.digest(sender: proof.sender.id))
            let batch = GroupBatch(groupID: id, revision: confirmation.revision, sender: GroupParticipant(proof.sender),
                                   messageID: confirmation.messageID, expiresAt: confirmation.expiresAt,
                                   expectedPolicy: nil, verificationPeer: peer.relayID, entries: [entry])
            do {
                guard try await queued(confirmation, account: account) else { continue }
                let result = try await client.post(.groupAdmit, batch, as: GroupAdmission.self)
                guard result.messageID == batch.messageID, result.deadline > clock.milliseconds,
                      result.deadline <= batch.expiresAt, result.deadline >= batch.expiresAt - 300_000
                else { throw Relay.Failure.invalidResponse }
                guard try await queued(confirmation, account: account) else { continue }
                let upload = GroupUpload(groupID: id, messageID: batch.messageID, delivery: delivery)
                do { _ = try await client.post(.groupSend, upload, as: Empty.self) }
                catch Relay.Failure.status(429) {
                    // Their inbox is full. That says nothing about the connection.
                    try await vault.transaction { state in
                        guard try state.enrolled().card == account.card, let place = state.groups[id]?
                            .pendingConfirmations.firstIndex(where: { $0.confirmation == confirmation }) else { return }
                        state.groups[id]?.pendingConfirmations[place].retry.backOff(now: clock.milliseconds)
                    }
                    continue
                }
            } catch {
                // A stale admission can race another departure. Leave the
                // proof queued until the next authenticated reconciliation.
                failure = failure ?? error
                continue
            }
            try await vault.transaction { state in
                guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
                state.groups[id]?.pendingConfirmations.removeAll { $0.confirmation == confirmation }
            }
        }
        if let failure { throw failure }
    }

    private func queued(_ confirmation: GroupConfirmation, account: Account) async throws -> Bool {
        let proof = confirmation.proof
        return try await vault.inspect { state, _ in
            guard try state.enrolled().card == account.card, proof.sender.card == account.card,
                  state.pendingGroupChanges?[proof.groupID] == nil,
                  let group = state.groups[proof.groupID], group.roster.revision == confirmation.revision,
                  !state.awaitsFriendConfirmation(proof.recipient.id),
                  group.pendingConfirmations.contains(where: { $0.confirmation == confirmation }),
                  group.proofs.contains(proof), state.contacts[proof.recipient.id]?.changed == false,
                  try state.groupProof(for: proof.recipient.card, in: proof.groupID) == proof else { return false }
            return true
        }
    }
}

extension LocalState {
    func hasGroupPeer(_ peer: UUID, in ready: Set<UUID>, now: Int64) -> Bool {
        guard let contact = contacts[peer], !contact.changed else { return false }
        return groups.values.contains { group in
            guard !group.active || ready.contains(group.roster.id) else { return false }
            if group.active, group.roster.member(peer)?.card == contact.card { return true }
            return group.previous.contains {
                $0.expiresAt.timeIntervalSince1970 * 1000 > Double(now) && $0.roster.member(peer)?.card == contact.card
            }
        }
    }

    mutating func acceptVerification(_ receipt: GroupReceipt, envelope: Envelope, now: Int64) throws -> Bool {
        let me = try enrolled().card, peer = receipt.sender.id
        guard receipt.verificationPeer == me.id.relayID, receipt.expectedPolicy == nil,
              envelope.attachmentID == nil, envelope.ciphertext == nil,
              envelope.sender == peer.relayID, envelope.recipient == me.id.relayID,
              envelope.deliveryID == receipt.deliveryID.relayID,
              try envelope.digest(sender: peer) == receipt.digest else { throw Relay.Failure.invalidResponse }
        guard let card = contacts[peer]?.card, let proof = receipt.proof(from: card, to: me)
        else { return false }
        let expected = GroupConfirmation(proof: proof, revision: receipt.revision, messageID: receipt.messageID,
                                         deliveryID: receipt.deliveryID, expiresAt: receipt.expiresAt)
        let packet = Packet(kind: envelope.kind, bytes: envelope.packet)
        return try receiveGroupConfirmation(packet, expected: expected, relayExpiry: envelope.expiresAt, now: now)
    }
}
