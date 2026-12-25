import Foundation
import SignalKit

// An independent, opaque token goes in each recipient's Signal-encrypted
// descriptor. Older descriptors have no token and never trigger a reply.
struct OpenTarget: Codable, Equatable, Sendable {
    let token: UUID
    let generation: UUID
    let period: UUID?
    // Their notice arrived before this phone could tell whether it counts.
    var opened: Bool?
    var openedAt: Int64?
}

struct PendingOpen: Codable, Equatable, Sendable {
    private(set) var deliveryID: UUID
    /// A day after the photo or video appeared. The other phone takes that moment from it.
    private(set) var expiresAt: Int64
    var packet: ControlPacket?
    var retry: VideoRetry?

    /// The relay had no room and stored nothing. As with an event, seal it again after the wait.
    mutating func backOff(now: Int64) {
        var retry = retry ?? VideoRetry()
        retry.wait(now: now, minimum: 60_000)
        self.retry = retry
        deliveryID = UUID()
        packet = nil
    }

    /// It appeared while this phone's clock was ahead, so this would end more than a day from now. As with an
    /// event, the relay refuses that for good, and a packet stays as it is unless the relay can't have taken it.
    mutating func correctExpiry(now: Int64) {
        let day = now + Snap.lifetimeMilliseconds
        guard expiresAt > (packet == nil ? day : ChatPacket.latestExpiry(now: now)) else { return }
        deliveryID = UUID()
        expiresAt = day
        packet = nil
    }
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
        case .text, .setting, .savedNotice: return nil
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
        tellGroup(opened: item, now: expiry - Snap.lifetimeMilliseconds)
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
        guard isCurrentAccount(account), var pending = pendingOpens?[id], pending.expiresAt > now,
              pending.retry?.isOver(at: now) != false,
              let item = history[id], item.openNotified == true, let token = item.openToken,
              let contact = openPeer(for: item, at: date),
              reaches(contact.card.id, now: now) else { return nil }
        if let group = item.group, !ready.contains(group.groupID) { return nil }
        let peer = contact.card.id
        pending.correctExpiry(now: now)
        let packet: ControlPacket
        if let frozen = pending.packet {
            packet = frozen
        } else {
            let notice = SnapOpen(deliveryID: pending.deliveryID, expiresAt: pending.expiresAt,
                                  sender: account.card.id, recipient: peer, groupID: item.group?.groupID, token: token)
            let engine = SignalEngine(id: account.card.id, records: records, pins: [peer: contact.card.identityKey])
            packet = try ControlPacket(engine.seal(notice.encode(), to: peer, now: now))
            records = try engine.records()
            pending.packet = packet
            pendingOpens?[id] = pending
        }
        return packet.delivery(to: peer, id: pending.deliveryID, expiresAt: pending.expiresAt)
    }

    // Authenticated stale notices are consumed without restoring expired history. One for a
    // saved item that is gone here still says when nobody can save it any more.
    // One that can't be judged yet is kept on its own item, because the packet
    // becomes unreadable if it waits on the relay through a conversation. One that can never
    // be valid has no effect.
    mutating func acceptOpen(_ notice: SnapOpen, from peer: UUID, delivery: UUID,
                             expiry: Int64, now: Int64, ready: Set<UUID>) throws {
        guard notice.deliveryID == delivery, notice.sender == peer, notice.recipient == account?.card.id,
              notice.sender != notice.recipient, notice.expiresAt >= Snap.lifetimeMilliseconds,
              try ChatPacket.checkWindow(issuedAt: notice.expiresAt - Snap.lifetimeMilliseconds,
                                         expiresAt: notice.expiresAt, relayExpiry: expiry, now: now)
        else { return }
        let thread = notice.groupID.map(ConversationID.group) ?? .direct(peer)
        guard let item = history.values.first(where: {
            $0.conversation == thread && $0.openTargets?[peer]?.token == notice.token
        }) else { return noteOpened(notice.token, by: peer, in: thread, now: now) }
        // A notice lasts a day from the moment the photo or video appeared.
        history[item.id]?.openTargets?[peer]?.openedAt = notice.expiresAt - Snap.lifetimeMilliseconds
        settleOpen(item.id, by: peer, now: now, ready: ready)
    }

    var holdsOpens: Bool {
        history.values.contains { $0.openTargets?.values.contains { $0.opened == true } == true }
    }

    mutating func settleOpens(now: Int64, ready: Set<UUID>) {
        for item in history.values {
            for (peer, target) in item.openTargets ?? [:] where target.opened == true {
                settleOpen(item.id, by: peer, now: now, ready: ready)
            }
        }
    }

    private mutating func settleOpen(_ id: UUID, by peer: UUID, now: Int64, ready: Set<UUID>) {
        guard let item = history[id] else { return }
        let status = openStatus(of: item, by: peer, now: now, ready: ready)
        if status == .sent {
            history[id]?.openedBy = (item.openedBy ?? []).union([peer])
            if let at = item.openTargets?[peer]?.openedAt { keep(.seen, at: at, by: peer, on: item, now: now) }
            history[id]?.openTargets?[peer] = nil
        } else {
            history[id]?.openTargets?[peer]?.opened = status == .queued ? true : nil
        }
    }

    /// Nil if this person's open doesn't count. Queued while the group hasn't
    /// refreshed or the original upload is uncertain.
    private func openStatus(of item: ChatItem, by peer: UUID, now: Int64, ready: Set<UUID>) -> SendStatus? {
        guard item.outgoing, let target = item.openTargets?[peer],
              item.available(at: Date(timeIntervalSince1970: Double(now) / 1000)),
              contacts[peer]?.suspensionGeneration == target.generation,
              canView(item), canMessage(peer, in: item.conversation) else { return nil }
        guard let group = item.group else { return item.status }
        guard let roster = try? roster(for: group.groupID), group.matches(roster),
              roster.member(peer)?.period == target.period else { return nil }
        return ready.contains(group.groupID) ? item.progress?.recipients[peer] : .queued
    }
}

extension Exchange {
    func syncOpens(account: Account, clock: SyncTime, ready: Set<UUID>, except stuck: Set<UUID> = []) async throws {
        let ids = try await vault.inspect { state, _ in
            state.pendingOpens?.filter { state.history[$0.key]?.author.map(stuck.contains) != true }.sorted { $0.value.expiresAt < $1.value.expiresAt }.map(\.key) ?? []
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
                } catch Relay.Failure.status(429) {
                    try await vault.transaction { state in
                        guard state.isCurrentAccount(account) else { return }
                        state.pendingOpens?[id]?.backOff(now: clock.milliseconds)
                    }
                    continue // A full inbox says nothing about the connection.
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
