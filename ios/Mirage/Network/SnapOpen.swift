import Foundation
import SignalKit

// An independent, opaque token goes in each recipient's Signal-encrypted
// descriptor. Older descriptors have no token and never trigger a reply.
struct OpenTarget: Codable, Equatable, Sendable {
    let token: UUID
    let generation: UUID
    let period: UUID?
}

struct PendingOpen: Codable, Equatable, Sendable {
    let deliveryID: UUID
    let expiresAt: Int64
    var packet: ControlPacket?
}

// The relay carries a normal attachment-free delivery. Only the two endpoints
// see the purpose, the original token and the optional group scope.
struct SnapOpen: Codable, Sendable {
    private static let prefix = Data("mirage-snap-open-v1\0".utf8)
    let deliveryID: UUID
    let expiresAt: Int64
    let sender: UUID
    let recipient: UUID
    let groupID: UUID?
    let token: UUID

    func encode() throws -> Data {
        try Self.prefix + JSONEncoder().encode(self)
    }

    static func decode(_ bytes: Data) throws -> Self? {
        guard bytes.starts(with: prefix) else { return nil }
        return try JSONDecoder().decode(Self.self, from: bytes.dropFirst(prefix.count))
    }
}

extension LocalState {
    mutating func rememberOpenToken(_ token: UUID, for id: UUID, from peer: UUID) {
        history[id]?.openToken = token
        history[id]?.openGeneration = contacts[peer]?.suspensionGeneration
    }

    private func openPeer(for item: ChatItem, at now: Date) -> Contact? {
        guard !item.outgoing, item.seenAt != nil, item.available(at: now),
              item.openToken != nil, let peer = item.author, let pin = contacts[peer],
              pin.suspensionGeneration == item.openGeneration, canView(item),
              canMessage(peer, in: item.conversation) else { return nil }
        switch item.content {
        case .photo, .video: break
        case .text, .setting: return nil
        }
        if let group = item.group {
            guard let roster = try? roster(for: group.groupID), group.matches(roster) else { return nil }
        }
        return pin
    }

    // Called by the renderer, independently of the earlier spend transaction.
    // No network or session work is needed while presenting a frame.
    mutating func noteSnapDisplayed(_ id: UUID, at now: Date) {
        guard let item = history[id], item.openNotified != true,
              openPeer(for: item, at: now) != nil else { return }
        let expiry = Int64(now.timeIntervalSince1970 * 1000) + Snap.lifetimeMilliseconds
        if pendingOpens == nil { pendingOpens = [:] }
        pendingOpens?[id] = PendingOpen(deliveryID: UUID(), expiresAt: expiry)
        history[id]?.openNotified = true
    }

    mutating func pruneOpens(now: Int64) {
        guard let pendingOpens, !pendingOpens.isEmpty else { return }
        let date = Date(timeIntervalSince1970: Double(now) / 1000)
        for (id, pending) in pendingOpens {
            guard pending.expiresAt > now, let item = history[id], openPeer(for: item, at: date) != nil else {
                self.pendingOpens?[id] = nil
                history[id]?.openToken = nil
                continue
            }
        }
    }

    mutating func prepareOpen(_ id: UUID, account: Account, ready: Set<UUID>, now: Int64) throws -> Envelope? {
        let date = Date(timeIntervalSince1970: Double(now) / 1000)
        guard isCurrentAccount(account), let pending = pendingOpens?[id], pending.expiresAt > now,
              let item = history[id], item.openNotified == true, let token = item.openToken,
              let contact = openPeer(for: item, at: date),
              !awaitsFriendConfirmation(contact.card.id) else { return nil }
        if let group = item.group, !ready.contains(group.groupID) { return nil }
        let peer = contact.card.id
        let packet: ControlPacket
        if let frozen = pending.packet {
            packet = frozen
        } else {
            let notice = SnapOpen(deliveryID: pending.deliveryID, expiresAt: pending.expiresAt,
                                  sender: account.card.id, recipient: peer, groupID: item.group?.groupID, token: token)
            let engine = SignalEngine(id: account.card.id, records: records, pins: [peer: contact.card.identityKey])
            packet = try ControlPacket(engine.seal(notice.encode(), to: peer))
            records = try engine.records()
            pendingOpens?[id]?.packet = packet
        }
        return packet.delivery(to: peer, id: pending.deliveryID, expiresAt: pending.expiresAt)
    }

    // Authenticated stale notices are consumed without restoring expired history.
    // Defer when the group has not refreshed or the original upload is uncertain.
    mutating func acceptOpen(_ notice: SnapOpen, from peer: UUID, delivery: UUID,
                             expiry: Int64, now: Int64, ready: Set<UUID>) throws -> Bool {
        guard notice.deliveryID == delivery, notice.sender == peer, notice.recipient == account?.card.id,
              notice.sender != notice.recipient, notice.expiresAt >= Snap.lifetimeMilliseconds,
              ChatPacket.validWindow(issuedAt: notice.expiresAt - Snap.lifetimeMilliseconds,
                                     expiresAt: notice.expiresAt, relayExpiry: expiry, now: now)
        else { throw ChatPacket.Failure.invalidDescriptor }
        let thread = notice.groupID.map(ConversationID.group) ?? .direct(peer)
        guard let item = history.values.first(where: {
            $0.conversation == thread && $0.openTargets?[peer]?.token == notice.token
        }), let target = item.openTargets?[peer], item.outgoing,
           item.available(at: Date(timeIntervalSince1970: Double(now) / 1000)),
           contacts[peer]?.suspensionGeneration == target.generation,
           canView(item), canMessage(peer, in: thread) else { return true }
        let status: SendStatus?
        if let group = item.group {
            guard let roster = try? roster(for: group.groupID), group.matches(roster),
                  roster.member(peer)?.period == target.period else { return true }
            guard ready.contains(group.groupID) else { return false }
            status = item.progress?.recipients[peer]
        } else {
            status = item.status
        }
        if status == .queued { return false }
        if status == .sent {
            history[item.id]?.openedBy = (item.openedBy ?? []).union([peer])
            history[item.id]?.openTargets?[peer] = nil
        }
        return true
    }
}

extension Exchange {
    func syncOpens(account: Account, clock: SyncTime, ready: Set<UUID>) async throws {
        let ids = try await vault.inspect { state, _ in
            state.pendingOpens?.sorted { $0.value.expiresAt < $1.value.expiresAt }.map(\.key) ?? []
        }
        let client = relay.authenticated(account)
        var failure: Error?
        for id in ids {
            try Task.checkCancellation()
            do {
                guard let envelope = try await vault.transaction({ state in
                    try state.prepareOpen(id, account: account, ready: ready, now: clock.milliseconds)
                }) else { continue }
                do {
                    _ = try await client.post(.send, envelope, as: Empty.self)
                } catch Relay.Failure.status(let code) where [400, 409, 413].contains(code) {
                    // A terminal rejection cannot be retried with a new Signal message.
                }
                try await vault.transaction { state in
                    guard state.isCurrentAccount(account),
                          state.pendingOpens?[id]?.deliveryID.relayID == envelope.deliveryID else { return }
                    state.pendingOpens?[id] = nil
                    state.history[id]?.openToken = nil
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
}
