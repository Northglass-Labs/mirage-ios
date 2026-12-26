import Foundation
import SignalKit

// The relay carries a normal attachment-free delivery. Only the two endpoints
// see what happened, the item it happened to and the optional group scope.
// A reaction also notifies the item's author, so that delivery tells the relay
// that it is one, and whether to a snap or to something in the chat.
struct ChatEvent: Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        case reaction(ItemReference, Reaction)
        case saved(notice: UUID, ItemReference, SavedKind)
        // Every notice since the last answer. Missing only in one stored before they were sent together.
        case savedConfirmed(notices: [UUID]?)
        // Never stored in an event. Builds 7 and 8 take it from the relay and ignore it.
        // In a group, a change of its icon goes along. So does the sender's username, except on a push.
        case marks([ItemMark], icon: GroupEmoji? = nil, name: Username? = nil)
        // Only in a group. Builds before 10 drop it.
        case friendOffer(FriendOffer)
        // Only between people with Stories. Never held: each names a story that is here or gone.
        case storyResponses([StoryResponse])
        case storiesDeleted([UUID])
    }

    private static let prefix = Data("mirage-chat-event-v1\0".utf8)
    let deliveryID: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let sender: UUID
    let recipient: UUID
    let groupID: UUID?
    let kind: Kind

    var thread: ConversationID { groupID.map(ConversationID.group) ?? .direct(sender) }

    func encode() throws -> Data {
        try Self.prefix + JSONEncoder().encode(self)
    }

    static func hasPrefix(_ bytes: Data) -> Bool { bytes.starts(with: prefix) }

    static func decode(_ bytes: Data) throws -> Self? {
        guard hasPrefix(bytes) else { return nil }
        return try JSONDecoder().decode(Self.self, from: bytes.dropFirst(prefix.count))
    }
}

enum SavedKind: String, Codable, Sendable {
    case photo, video

    func notice(from name: String) -> String { "\(name) saved your \(rawValue)" }
}

struct PendingEvent: Codable, Equatable, Sendable {
    let peer: UUID
    // A packet sealed before a suspension belongs to a discarded session.
    let generation: UUID
    let thread: ConversationID
    let kind: ChatEvent.Kind
    private(set) var deliveryID: UUID
    private(set) var expiresAt: Int64
    var packet: ControlPacket?
    // Only a save notice has this. It outlives its deliveries, until it's confirmed.
    var renewUntil: Int64?
    var retry: VideoRetry?
    // Both memberships when a group item was saved.
    var membership: GroupMessageContext?
    var save: UnfinishedSave?
    // The relay has finished with this delivery. The answer, or the next one, is still to come.
    var delivered: Bool?

    /// The relay had no room and stored nothing. Seal the event again when its turn comes,
    /// because a packet kept through a long wait could outlive the keys that open it.
    mutating func backOff(now: Int64) {
        var retry = retry ?? VideoRetry()
        retry.wait(now: now, minimum: 60_000)
        self.retry = retry
        deliveryID = UUID()
        packet = nil
    }

    /// A new delivery of the same event, with a full day to arrive.
    mutating func renew(now: Int64) {
        deliveryID = UUID()
        expiresAt = now + Snap.lifetimeMilliseconds
        packet = nil
        delivered = nil
    }

    /// This phone's clock was ahead, so the event would end more than a day from now. The relay refuses that
    /// for good. A packet that may have been sent stays as it is, unless the relay can't have taken it.
    mutating func correctExpiry(now: Int64) {
        // An offer says itself when it was made, and the other phone ignores one from the future without a
        // word. If the relay refuses it, it can be made again.
        if case .friendOffer = kind { return }
        if expiresAt > (packet == nil ? now + Snap.lifetimeMilliseconds : ChatPacket.latestExpiry(now: now)) { renew(now: now) }
    }

    // One entry for each person and item, so a newer choice replaces an older one.
    static func reactionKey(_ reference: ItemReference, in thread: ConversationID, for peer: UUID) -> String {
        let scope = switch thread {
        case .direct(let id): "direct/" + id.relayID
        case .group(let id): "group/" + id.relayID
        }
        return "reaction/\(peer.relayID)/\(scope)/\(reference.author.relayID)/\(reference.message.relayID)"
    }
}

/// An authentic event that can't be applied yet. Signal keeps the keys for an unread
/// packet through only a few replies, so it is opened once and waits here instead.
struct HeldEvent: Codable, Equatable, Sendable {
    // The relay keeps at most this many deliveries waiting for one person.
    static let limit = 100

    let event: ChatEvent
    // The sender's when it arrived. A later suspension ends its right to apply.
    let generation: UUID
}

extension LocalState {
    mutating func queueReaction(_ reaction: Reaction, to reference: ItemReference, in thread: ConversationID,
                                for peers: [UUID], now: Int64) {
        var events = pendingEvents ?? [:]
        for peer in peers {
            guard let generation = contacts[peer]?.suspensionGeneration else { continue }
            let key = PendingEvent.reactionKey(reference, in: thread, for: peer)
            // A choice the relay had no room for keeps its wait.
            events[key] = PendingEvent(peer: peer, generation: generation, thread: thread,
                                       kind: .reaction(reference, reaction), deliveryID: UUID(),
                                       expiresAt: now + Snap.lifetimeMilliseconds, retry: events[key]?.retry)
        }
        pendingEvents = events
    }

    /// The item a queued reaction still belongs to: it exists, this is still the
    /// person's choice, and the recipient still qualifies.
    private func target(of pending: PendingEvent, now: Int64) -> ChatItem? {
        guard case let .reaction(reference, reaction) = pending.kind, pending.expiresAt > now, let me = account?.card.id,
              contacts[pending.peer]?.suspensionGeneration == pending.generation,
              let item = item(reference, in: pending.thread), item.reactions?[me] == reaction,
              reactionPeers(for: item, at: Date(timeIntervalSince1970: Double(now) / 1000)).contains(pending.peer)
        else { return nil }
        return item
    }

    /// The recipient is who they were when this was queued, and both people are still in the conversation.
    private func reaches(_ pending: PendingEvent) -> Bool {
        guard contacts[pending.peer]?.suspensionGeneration == pending.generation,
              canMessage(pending.peer, in: pending.thread) else { return false }
        return pending.membership.map(lasts) != false
    }

    /// Nothing else holds this event back. Its turn may still depend on the relay or the group.
    private func isDue(_ pending: PendingEvent, now: Int64) -> Bool {
        guard pending.retry?.isOver(at: now) != false else { return false }
        switch pending.kind {
        case .reaction:
            return target(of: pending, now: now).map { delivery(of: $0, to: pending.peer) == .sent } == true
        case .saved:
            // An item can be saved before its author's version is known. The notice waits for that.
            return reaches(pending) && pending.delivered != true && (pending.renewUntil ?? 0) > now
                && build7Peers?.contains(pending.peer) == true && pending.save.map({ $0.until <= now }) != false
        case .marks: return false
        case .friendOffer(let offer):
            return pendingFriendRequests?[offer.id] != nil && reaches(pending) && pending.expiresAt > now
        case .storyResponses, .storiesDeleted: return reaches(pending) && pending.expiresAt > now
        case .savedConfirmed:
            // A packet that may have been sent already is only sent again. It isn't another answer.
            return reaches(pending) && pending.expiresAt > now && build7Peers?.contains(pending.peer) == true
                && (pending.packet != nil || (receipts[.saveAnswer(to: pending.peer)] ?? 0) <= now)
        }
    }

    /// Each kind ends in its own way. What stays must expire later than now, or the sweep that
    /// calls this would run again at once.
    mutating func pruneEvents(now: Int64) {
        for (key, pending) in pendingEvents ?? [:] {
            switch pending.kind {
            case .reaction:
                if target(of: pending, now: now) == nil { pendingEvents?[key] = nil }
            case .saved(let notice, _, _):
                if !reaches(pending) || (pending.renewUntil ?? 0) <= now { endNotice(notice) }
                else if pending.expiresAt <= now { pendingEvents?[key]?.renew(now: now) }
            case .savedConfirmed(let notices):
                if notices == nil || !reaches(pending) || pending.expiresAt <= now { pendingEvents?[key] = nil }
            case .marks: pendingEvents?[key] = nil
            case .storyResponses, .storiesDeleted:
                if !reaches(pending) || pending.expiresAt <= now { pendingEvents?[key] = nil }
            case .friendOffer(let offer):
                guard pendingFriendRequests?[offer.id] == nil || !reaches(pending) || pending.expiresAt <= now else { continue }
                withdraw(offer, key: key)
            }
        }
        heldEvents = heldEvents?.filter { isCurrent($0.value, now: now) }
    }

    /// It never left this phone, so the owner can ask again.
    mutating func withdraw(_ offer: FriendOffer, key: String) {
        pendingEvents?[key] = nil
        pendingFriendRequests?[offer.id] = nil
    }

    mutating func prepareEvent(_ key: String, account: Account, ready: Set<UUID>, now: Int64) throws -> Envelope? {
        guard isCurrentAccount(account), var pending = pendingEvents?[key], isDue(pending, now: now),
              let contact = contacts[pending.peer], reaches(pending.peer, now: now) else { return nil }
        var groupID: UUID?
        if case .group(let group) = pending.thread {
            groupID = group
            // The other phone can't accept this before the check that lets it trust this one.
            guard ready.contains(group), groups[group]?.pendingConfirmations.contains(where: {
                $0.confirmation.proof.recipient.id == pending.peer
            }) == false else { return nil }
        }
        let peer = contact.card.id
        pending.correctExpiry(now: now)
        let packet: ControlPacket
        if let frozen = pending.packet {
            packet = frozen
        } else {
            switch pending.kind {
            case .reaction, .marks, .friendOffer, .storyResponses, .storiesDeleted: break
            case .saved, .savedConfirmed:
                // It may have waited for most of its day.
                pending.renew(now: now)
                // From here on it may have been sent, so a failed save can't withdraw it.
                pending.save = nil
            }
            let event = ChatEvent(deliveryID: pending.deliveryID, issuedAt: pending.expiresAt - Snap.lifetimeMilliseconds,
                                  expiresAt: pending.expiresAt, sender: account.card.id, recipient: peer,
                                  groupID: groupID, kind: pending.kind)
            let engine = SignalEngine(id: account.card.id, records: records, pins: [peer: contact.card.identityKey])
            packet = try ControlPacket(engine.seal(event.encode(), to: peer, now: now))
            records = try engine.records()
            pending.packet = packet
            pendingEvents?[key] = pending
            if case .savedConfirmed = pending.kind {
                receipts[.saveAnswer(to: peer)] = now + SaveNotice.answerInterval
            }
        }
        var envelope = packet.delivery(to: peer, id: pending.deliveryID, expiresAt: pending.expiresAt)
        switch pending.kind {
        case .friendOffer: envelope.alert = true
        case let .reaction(reference, reaction):
            // The relay can't tell whose item it is, so only what goes to its author may ask.
            if reaction.emoji != nil, reference.author == peer, let item = item(reference, in: pending.thread) {
                envelope.alert = true
                envelope.reaction = item.isSnap ? "snap" : "chat"
            }
        case .saved, .savedConfirmed, .marks, .storyResponses, .storiesDeleted: break
        }
        return envelope
    }

    /// The relay took this delivery or never will. Either way a save notice waits out its day.
    mutating func finishDelivery(of key: String) {
        guard pendingEvents?[key]?.renewUntil != nil else {
            pendingEvents?[key] = nil
            return
        }
        pendingEvents?[key]?.packet = nil
        pendingEvents?[key]?.retry = nil
        pendingEvents?[key]?.delivered = true
    }

    /// Return true once the delivery is finished with. Its event has then been applied,
    /// held or found to have no effect, and the caller commits the session that opened it.
    mutating func acceptEvent(_ event: ChatEvent, from peer: UUID, delivery: UUID, expiry: Int64, now: Int64,
                              ready: Set<UUID>) throws -> Bool {
        guard event.deliveryID == delivery, event.sender == peer, event.recipient == account?.card.id,
              event.sender != event.recipient else { return true }
        do {
            guard try ChatPacket.checkWindow(issuedAt: event.issuedAt, expiresAt: event.expiresAt,
                                             relayExpiry: expiry, now: now) else { return true }
        } catch {
            // A save notice comes again in a new delivery. The others have only this one.
            switch event.kind {
            case .reaction, .marks, .friendOffer, .storyResponses, .storiesDeleted: throw error
            case .saved, .savedConfirmed: return true
            }
        }
        guard let contact = contacts[peer] else { return true }
        let key: String
        switch event.kind {
        case let .reaction(reference, reaction):
            // An emoji this phone doesn't know never becomes valid, so trying again can't help.
            guard reaction.emoji.map(Emoji.isValid) != false else { return true }
            key = PendingEvent.reactionKey(reference, in: event.thread, for: peer)
        case .friendOffer:
            guard event.groupID != nil else { return true }
            key = "offer/\(peer.relayID)"
        case let .saved(notice, _, _):
            key = "saved/\(peer.relayID)/\(notice.relayID)"
        case let .savedConfirmed(notices):
            for notice in notices ?? [] { confirmNotice(notice, by: peer, in: event.thread) }
            return true
        case .marks(let marks, let icon, let name):
            adopt(name, from: peer, now: now)
            if case .group(let id) = event.thread { adopt(icon, for: id, from: peer, now: now) }
            acceptMarks(marks, from: peer, in: event.thread, until: expiry, now: now, ready: ready)
            return true
        case .storyResponses(let responses):
            if event.groupID == nil, contact.isFriend { acceptStoryResponses(responses, from: peer, now: now) }
            return true
        case .storiesDeleted(let messages):
            if event.groupID == nil, contact.isFriend { acceptStoryDeletion(messages, from: peer, now: now) }
            return true
        }
        let held = HeldEvent(event: event, generation: contact.suspensionGeneration)
        guard !settle(held, now: now, ready: ready, arriving: nil) else { return true }

        var events = heldEvents ?? [:]
        if case let .reaction(_, reaction) = event.kind, case let .reaction(_, newest) = events[key]?.event.kind,
           newest.revision >= reaction.revision { return true }
        events[key] = held
        // Only this person's own events make room for each other.
        let own = events.filter { $0.value.event.sender == peer }
        if own.count > HeldEvent.limit, let oldest = own.min(by: { $0.value.event.issuedAt < $1.value.event.issuedAt }) {
            events[oldest.key] = nil
        }
        heldEvents = events
        return true
    }

    /// Try every held event again. `arriving` names the senders of deliveries this sync couldn't
    /// take. It is nil unless the whole inbox has been tried, as anything could still be in it.
    /// The last one made is the last to apply, because its chat is the one that a tap on the notification opens.
    mutating func settleEvents(now: Int64, ready: Set<UUID>, arriving: Set<UUID>? = nil) {
        let events = (heldEvents ?? [:]).sorted {
            ($0.value.event.issuedAt, $0.key) < ($1.value.event.issuedAt, $1.key)
        }
        for (key, held) in events where settle(held, now: now, ready: ready, arriving: arriving) {
            heldEvents?[key] = nil
        }
    }

    private func isCurrent(_ held: HeldEvent, now: Int64) -> Bool {
        guard held.event.expiresAt > now, let contact = contacts[held.event.sender], !contact.changed,
              contact.suspensionGeneration == held.generation else { return false }
        // A save is judged by who was in the group when it happened.
        if case .saved = held.event.kind { return true }
        return held.event.groupID.map { groups[$0]?.active != false } ?? true
    }

    /// Apply an event, or find that it never can be. Return false to keep holding it.
    private mutating func settle(_ held: HeldEvent, now: Int64, ready: Set<UUID>, arriving: Set<UUID>?) -> Bool {
        let event = held.event, peer = event.sender
        guard isCurrent(held, now: now) else { return true }
        // Membership can't be judged from a roster that failed to refresh.
        if let group = event.groupID, groups[group]?.active == true, !ready.contains(group) { return false }
        let reference: ItemReference, reaction: Reaction
        switch event.kind {
        case .reaction(let item, let choice): (reference, reaction) = (item, choice)
        case .saved(let notice, let item, let kind):
            return acceptSave(of: item, kind, notice: notice, event: event, now: now) || arriving?.contains(peer) == false
        case .friendOffer(let offer):
            guard let group = event.groupID else { return true }
            // The change that brought them into the group may still be on its way.
            guard canMessage(peer, in: .group(group)) else { return arriving?.contains(peer) == false }
            review(offer, from: peer, in: group, now: now)
            return true
        case .savedConfirmed, .marks, .storyResponses, .storiesDeleted: return true
        }
        guard let item = item(reference, in: event.thread) else {
            let expected = arriving?.contains(reference.author) ?? true
            return !expected && !videoInbox.values.contains { $0.sender.id == reference.author && $0.story != true }
        }
        guard item.available(at: Date(timeIntervalSince1970: Double(now) / 1000)), shares(item, with: peer) else {
            // The check that lets this phone trust them may be one of the deliveries it couldn't take.
            return arriving?.contains(peer) == false
        }
        let status = delivery(of: item, to: peer)
        if status == .sent { keep(reaction, from: peer, on: item.id) }
        return status != .queued
    }
}

extension Exchange {
    func syncEvents(account: Account, clock: SyncTime, ready: Set<UUID>, except stuck: Set<UUID> = []) async throws {
        let keys = try await vault.inspect { state, _ in
            state.pendingEvents?.filter { !stuck.contains($0.value.peer) }.sorted { $0.value.expiresAt < $1.value.expiresAt }.map(\.key) ?? []
        }
        let client = relay.authenticated(account)
        var failure: Error?
        for key in keys {
            try Task.checkCancellation()
            do {
                guard let envelope = try await vault.transaction({ state in
                    try state.prepareEvent(key, account: account, ready: ready, now: clock.milliseconds)
                }) else { continue }
                var rejected = false
                do {
                    _ = try await client.post(.send, envelope, as: Empty.self)
                } catch Relay.Failure.status(let code) where [400, 409, 413].contains(code) {
                    // A terminal rejection cannot be retried with a new Signal message.
                    rejected = true
                } catch Relay.Failure.status(429) {
                    // This person's copy waits, even if a newer choice took its place during the request.
                    try await vault.transaction { state in
                        guard state.isCurrentAccount(account) else { return }
                        state.pendingEvents?[key]?.backOff(now: clock.milliseconds)
                    }
                    continue // A full inbox says nothing about the connection.
                }
                try await vault.transaction { [rejected] state in
                    // A newer choice may have taken this place during the request.
                    guard state.isCurrentAccount(account),
                          state.pendingEvents?[key]?.deliveryID.relayID == envelope.deliveryID else { return }
                    if rejected, case .friendOffer(let offer) = state.pendingEvents?[key]?.kind {
                        state.withdraw(offer, key: key)
                    } else {
                        state.finishDelivery(of: key)
                    }
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
}
