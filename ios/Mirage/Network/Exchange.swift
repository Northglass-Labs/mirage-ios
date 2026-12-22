import Foundation
import SignalKit

struct Envelope: Codable, Sendable {
    let deliveryID: String
    let recipient: String
    let expiresAt: Int64
    let kind: UInt8
    let packet: Data
    let attachmentID: String?
    let ciphertext: Data?
    let sender: String?
    var group: GroupReceipt?
}

private struct Entry: Decodable, Sendable {
    let deliveryID: UUID
    let sender: UUID
    let expiresAt: Int64
}

private struct Page: Decodable {
    struct Row: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
    }
    let entries: [Row]
    let cursor: Int?
}

struct SyncTime: Sendable {
    let now: Date
    private let start = ContinuousClock.now
    init(_ now: Date) { self.now = now }

    var milliseconds: Int64 {
        let elapsed = start.duration(to: .now).components
        return Int64(now.timeIntervalSince1970 * 1000) + elapsed.seconds * 1000
            + elapsed.attoseconds / 1_000_000_000_000_000
    }
}

actor Exchange {
    enum Failure: Error { case policyChanged }

    let vault: Vault
    let relay: Relay
    private var syncing = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(vault: Vault, relay: Relay) {
        self.vault = vault
        self.relay = relay
    }

    func sendText(_ body: String, to peer: UUID, expectedPolicy: ChatPolicy) async throws -> UUID {
        try await sendChat(to: peer) { policy, _ in
            guard policy == expectedPolicy else { throw Failure.policyChanged }
            return .text(body: body, policy: policy)
        }
    }

    func setDuration(_ duration: ChatDuration, for peer: UUID) async throws -> UUID {
        try await sendChat(to: peer) { policy, sender in
            guard policy.revision < UInt64.max - 1 else { throw ChatPacket.Failure.invalidPolicy }
            return .setting(policy: ChatPolicy(duration: duration, revision: policy.revision + 1, author: sender))
        }
    }

    private func sendChat(to peer: UUID,
                          payload: @Sendable (ChatPolicy, UUID) throws -> ChatPacket.Payload) async throws -> UUID {
        try await vault.transaction { state in
            let me = try state.enrolled().card
            guard let contact = state.contacts[peer], contact.canSend else { throw Pairing.Failure.notReady }
            let engine = SignalEngine(id: me.id, records: state.records, pins: [peer: contact.card.identityKey])
            return try state.queueChat(payload(contact.policy, me.id), to: peer, using: engine)
        }
    }

    func send(_ photo: SealedPhoto, to peer: UUID, seconds: Int?, retention: Retention,
              expectedPolicy: ChatPolicy? = nil) async throws -> UUID {
        let issuedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try PhotoCodec.verifyDigest(photo.ciphertext, expected: photo.digest)
        let id = UUID(), delivery = UUID()
        return try await vault.transaction(staging: photo.ciphertext, id: id) { state in
            let me = try state.enrolled().card
            guard let contact = state.contacts[peer], contact.canSend else { throw Pairing.Failure.notReady }
            if retention == .saved, expectedPolicy != contact.policy { throw Failure.policyChanged }
            let snap = try Snap(senderID: me.id, recipientID: peer, issuedAt: issuedAt, digest: photo.digest,
                                key: photo.key, seconds: seconds, retention: retention,
                                messageID: delivery, attachmentID: id,
                                policy: retention == .saved ? contact.policy : nil)
            let engine = SignalEngine(id: me.id, records: state.records, pins: [peer: contact.card.identityKey])
            let packet = try engine.seal(JSONEncoder().encode(snap), to: peer)
            state.records = try engine.records()
            state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: true)
            state.contacts[peer]?.outbox.append(Outgoing(deliveryID: delivery, expiresAt: snap.expiresAt,
                                                        packet: packet, attachmentID: id))
            state.statuses[delivery] = SendRecord(recipient: peer, issuedAt: issuedAt, status: .queued,
                                                   assetID: retention == .saved ? id : nil)
            return delivery
        }
    }

    func sync(now: Date) async throws {
        let clock = SyncTime(now)
        if syncing { await withCheckedContinuation { waiting.append($0) } }
        syncing = true
        defer {
            if waiting.isEmpty { syncing = false } else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        let (account, queue) = try await vault.transaction { state in
            state.receipts = state.receipts.filter { $0.value > clock.milliseconds }
            return (try state.enrolled(), state.contacts.flatMap { peer, contact in
                contact.outbox.map { (peer, $0) }
            })
        }
        let client = relay.authenticated(account)
        var failure: Error?
        for (peer, item) in queue {
            try Task.checkCancellation()
            do { try await upload(item, to: peer, client: client, clock: clock) }
            catch { failure = failure ?? error }
        }
        do { try await Pairing(vault: vault, relay: relay).replenish() }
        catch { failure = failure ?? error }

        let groups = GroupService(vault: vault, relay: relay)
        var refreshed = Set<UUID>()
        do {
            let result = try await groups.refreshGroups()
            refreshed = result.ready
            failure = failure ?? result.failure
            try await groups.uploadConfirmations(account: account, clock: clock, ready: refreshed)
        } catch { failure = failure ?? error }
        do { try await uploadGroups(account: account, clock: clock, ready: refreshed) }
        catch { failure = failure ?? error }

        var cursor: Int?
        var deferred: [Entry] = []
        // 100 outstanding reservations, 25 entries per page.
        for _ in 0..<4 {
            let page = try await client.post(.list, cursor.map { ["cursor": $0] } ?? [:], as: Page.self)
            for row in page.entries {
                try Task.checkCancellation()
                guard let entry = row.entry else { failure = failure ?? Relay.Failure.invalidResponse; continue }
                do {
                    if try await receive(entry, account: account, client: client, clock: clock, groupsReady: refreshed) {
                        deferred.append(entry)
                    }
                } catch { failure = failure ?? error }
            }
            guard let next = page.cursor, next > (cursor ?? 0) else { break }
            cursor = next
        }
        if try await vault.inspect({ state, _ in
            state.groups.values.contains { $0.active && $0.pendingPolicy != nil }
                || state.groupOutbox.values.contains { $0.timer != nil }
        }) {
            do {
                let result = try await groups.refreshGroups()
                refreshed = result.ready
                failure = failure ?? result.failure
                try await vault.transaction { state in
                    guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
                    state.reconcileGroupTimers(ready: result.ready, now: clock.milliseconds)
                }
            } catch {
                refreshed = []
                failure = failure ?? error
            }
        }
        // A later confirmation can unlock user content from an earlier page.
        for entry in deferred {
            try Task.checkCancellation()
            do {
                _ = try await receive(entry, account: account, client: client, clock: clock, groupsReady: refreshed)
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func upload(_ item: Outgoing, to peer: UUID, client: Relay, clock: SyncTime) async throws {
        guard let request = try await vault.prepare(item, peer: peer, clock: clock) else { return }
        let status: SendStatus
        do {
            _ = try await client.post(.send, request, as: Empty.self)
            status = .sent
        } catch Relay.Failure.status(let code) where [400, 409, 413].contains(code) {
            status = .failed
        }
        try await vault.transaction { state in
            guard state.contacts[peer]?.outbox.contains(item) == true else { return }
            state.finish(item, peer: peer, status: status)
        }
    }

    enum Action { case skip, fetch, acknowledge, deferContent }

    /// Returns true only when user content may become eligible later in this pass.
    private func receive(_ entry: Entry, account: Account, client: Relay, clock: SyncTime,
                         groupsReady: Set<UUID>) async throws -> Bool {
        guard entry.expiresAt > clock.milliseconds else { return false }
        let peer = entry.sender
        let receipt = Receipt.delivery(sender: peer, id: entry.deliveryID)
        let request = ["deliveryID": entry.deliveryID.uuidString.lowercased()]
        var action = try await vault.transaction { state -> Action in
            if state.receipts[receipt] != nil { return .acknowledge }
            return state.contacts[peer]?.canConfirm == true ||
                state.hasGroupPeer(peer, in: groupsReady, now: clock.milliseconds) ? .fetch : .skip
        }
        if action == .fetch {
            let envelope = try await client.post(.fetch, request, as: Envelope.self)
            guard envelope.deliveryID == request["deliveryID"], envelope.sender == peer.uuidString.lowercased(),
                  envelope.recipient == account.card.id.uuidString.lowercased(),
                  envelope.expiresAt == entry.expiresAt, (2...3).contains(envelope.kind),
                  (1...65_536).contains(envelope.packet.count),
                  (envelope.attachmentID == nil) == (envelope.ciphertext == nil) else {
                throw Relay.Failure.invalidResponse
            }
            let packet = Packet(kind: envelope.kind, bytes: envelope.packet)
            if let bytes = envelope.ciphertext, !(29...PhotoCodec.maximumCiphertextBytes).contains(bytes.count) {
                throw PhotoCodec.Failure.invalidSize
            }
            if let group = envelope.group {
                let asset = UUID()
                action = try await vault.transaction(staging: envelope.ciphertext, id: asset) { state in
                    guard try state.enrolled().card == account.card else { return .skip }
                    return try state.receiveGroup(envelope, receipt: group, localID: asset,
                                                  now: clock.milliseconds, ready: groupsReady)
                }
            } else if let bytes = envelope.ciphertext {
                let asset = UUID()
                action = try await vault.transaction(staging: bytes, id: asset) { state in
                    let now = clock.milliseconds
                    guard entry.expiresAt > now, try state.enrolled().card == account.card,
                          let contact = state.contacts[peer], contact.canConfirm,
                          try state.checkIdentity(packet, from: peer) else { return .skip }
                    guard contact.canSend else { return .deferContent }
                    let engine = SignalEngine(id: account.card.id, records: state.records,
                                              pins: [peer: contact.card.identityKey])
                    let snap = try JSONDecoder().decode(Snap.self, from: engine.open(packet, from: peer))
                    guard snap.groupID == nil, snap.senderID == peer, snap.recipientID == account.card.id,
                          snap.messageID == entry.deliveryID,
                          snap.attachmentID.uuidString.lowercased() == envelope.attachmentID,
                          ChatPacket.validWindow(issuedAt: snap.issuedAt, expiresAt: snap.expiresAt,
                                                 relayExpiry: entry.expiresAt, now: now) else {
                        throw Snap.Failure.invalidDescriptor
                    }
                    try PhotoCodec.verifyDigest(bytes, expected: snap.digest)
                    let message = Receipt.message(sender: peer, id: snap.messageID)
                    if state.receipts[message] == nil {
                        state.recordPhoto(StoredPhoto(snap: snap, assetID: asset), outgoing: false)
                        state.receipts[message] = snap.expiresAt
                    }
                    state.records = try engine.records()
                    state.receipts[receipt] = snap.expiresAt
                    return .acknowledge
                }
            } else {
                action = try await vault.transaction { state in
                    let now = clock.milliseconds
                    guard entry.expiresAt > now, try state.enrolled().card == account.card,
                          let contact = state.contacts[peer], contact.canConfirm else { return .skip }
                    if !contact.canSend {
                        return try state.receiveConfirmation(packet, from: peer, deliveryID: entry.deliveryID,
                                                             relayExpiry: entry.expiresAt, now: now)
                            ? .acknowledge : .deferContent
                    }
                    return try state.receiveChat(packet, from: peer, deliveryID: entry.deliveryID,
                                                 relayExpiry: entry.expiresAt, now: now)
                        ? .acknowledge : .skip
                }
            }
        }
        if action == .acknowledge { _ = try await client.post(.ack, request, as: Empty.self) }
        return action == .deferContent
    }
}

private extension Vault {
    // Recheck the live queue and read its asset without yielding to another transaction.
    func prepare(_ item: Outgoing, peer: UUID, clock: SyncTime) throws -> Envelope? {
        let ready = try transaction { state in
            guard let contact = state.contacts[peer], contact.outbox.contains(item) else { return false }
            guard item.expiresAt > clock.milliseconds else {
                state.finish(item, peer: peer, status: .failed)
                return false
            }
            if item.isConfirmation { return item.attachmentID == nil && contact.canConfirm }
            return contact.canSend
        }
        guard ready else { return nil }
        var bytes: Data?
        if let id = item.attachmentID { bytes = try read(id) }
        return Envelope(deliveryID: item.deliveryID.uuidString.lowercased(),
                        recipient: peer.uuidString.lowercased(), expiresAt: item.expiresAt,
                        kind: item.packet.kind, packet: item.packet.bytes,
                        attachmentID: item.attachmentID?.uuidString.lowercased(), ciphertext: bytes, sender: nil)
    }
}
