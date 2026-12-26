import Foundation
import SignalKit

/// Only the Signal ciphertext crosses the relay. The type and both parties are authenticated.
struct ChatPacket: Codable, Sendable {
    enum Payload: Codable, Sendable {
        case confirmation(senderKey: Data, recipientKey: Data)
        case text(body: String, policy: ChatPolicy)
        case setting(policy: ChatPolicy)
    }

    enum Failure: Error { case invalidDescriptor, invalidText, invalidPolicy, wrongClock }

    let version: Int
    let deliveryID: UUID
    let senderID: UUID
    let recipientID: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let payload: Payload
    /// What a text answers. Earlier builds leave it out and ignore it.
    var reply: ItemReference?
    /// It answers a story, which is in no chat. Earlier builds show the text alone.
    var story: Bool?
    /// The sender's username, for anyone who missed a change.
    var name: Username?

    static func isValidText(_ body: String) -> Bool {
        body.utf8.count <= 4_096 && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // The relay caps a fast sender's deadline at 24 hours from admission.
    static func validWindow(issuedAt: Int64, expiresAt: Int64, relayExpiry: Int64, now: Int64) -> Bool {
        timesMatch(issuedAt: issuedAt, expiresAt: expiresAt, relayExpiry: relayExpiry)
            && now >= 0 && issuedAt - 300_000 <= now && relayExpiry > now
    }

    /// Everything in a chat is on its way for one day.
    static func lastsOneDay(issuedAt: Int64, expiresAt: Int64) -> Bool {
        issuedAt >= 0 && expiresAt > issuedAt && expiresAt - issuedAt == Snap.lifetimeMilliseconds
    }

    private static func timesMatch(issuedAt: Int64, expiresAt: Int64, relayExpiry: Int64) -> Bool {
        lastsOneDay(issuedAt: issuedAt, expiresAt: expiresAt)
            && relayExpiry <= expiresAt && relayExpiry >= expiresAt - 300_000
    }

    /// The relay takes nothing that ends after this. Its own clock only goes forward, so what it would refuse
    /// for that now, it never took before either. Such a packet can be sealed again. If this phone's clock is
    /// behind, the other phone may get it twice, which changes nothing there.
    static func latestExpiry(now: Int64) -> Int64 { now + Snap.lifetimeMilliseconds + 300_000 }

    /// For something that is discarded if it can never be valid. Returns false if its times don't match,
    /// whatever the time is now. Throws if they do and only this phone's clock is against it. The packet
    /// then stays on the relay, as if unopened, and is tried again on every sync until the clock is right.
    static func checkWindow(issuedAt: Int64, expiresAt: Int64, relayExpiry: Int64, now: Int64) throws -> Bool {
        guard timesMatch(issuedAt: issuedAt, expiresAt: expiresAt, relayExpiry: relayExpiry) else { return false }
        guard validWindow(issuedAt: issuedAt, expiresAt: expiresAt, relayExpiry: relayExpiry, now: now)
        else { throw Failure.wrongClock }
        return true
    }

    /// A valid confirmation has no history event.
    func event(from sender: Card, to recipient: Card, delivery: UUID, relayExpiry: Int64,
               now: Int64) throws -> (content: ChatItem.Content, policy: ChatPolicy)? {
        guard version == 1, senderID == sender.id, recipientID == recipient.id, senderID != recipientID,
              Self.lastsOneDay(issuedAt: issuedAt, expiresAt: expiresAt) else { throw Failure.invalidDescriptor }
        guard deliveryID == delivery,
              try Self.checkWindow(issuedAt: issuedAt, expiresAt: expiresAt, relayExpiry: relayExpiry, now: now)
        else { throw MismatchedPacket() }
        switch payload {
        case let .confirmation(senderKey, recipientKey):
            guard senderKey == sender.identityKey, recipientKey == recipient.identityKey else {
                throw Pairing.Failure.invalidConfirmation
            }
            return nil
        case let .text(body, policy):
            guard Self.isValidText(body) else { throw Failure.invalidText }
            guard policy.isValid(between: senderID, and: recipientID) else { throw Failure.invalidPolicy }
            return (.text(body), policy)
        case let .setting(policy):
            guard policy.author == senderID, policy.isValid(between: senderID, and: recipientID) else {
                throw Failure.invalidPolicy
            }
            return (.setting, policy)
        }
    }
}

extension LocalState {
    @discardableResult
    mutating func queueChat(_ payload: ChatPacket.Payload, to peer: UUID, reply: ItemReference? = nil, story: Bool = false,
                            using engine: SignalEngine) throws -> UUID {
        let me = try enrolled().card
        guard let contact = contacts[peer], contact.canConfirm || contact.canSend else {
            throw Pairing.Failure.notReady
        }
        let id = UUID(), now = Int64(Date().timeIntervalSince1970 * 1000)
        let chat = ChatPacket(version: 1, deliveryID: id, senderID: me.id, recipientID: peer,
                              issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds, payload: payload, reply: reply,
                              story: story ? true : nil, name: username)
        let event = try chat.event(from: me, to: contact.card, delivery: id, relayExpiry: chat.expiresAt, now: now)
        guard event == nil ? contact.canConfirm : contact.canSend else { throw Pairing.Failure.notReady }
        let packet = try engine.seal(JSONEncoder().encode(chat), to: peer, now: now)
        records = try engine.records()
        contacts[peer]?.outbox.append(Outgoing(deliveryID: id, expiresAt: chat.expiresAt, packet: packet,
                                               attachmentID: nil, isConfirmation: event == nil))
        if let event {
            record(event.content, id: id, peer: peer, issuedAt: now, outgoing: true, policy: event.policy, message: id,
                   reply: reply, story: story)
            statuses[id] = SendRecord(recipient: peer, issuedAt: now, status: .queued)
            // In the same commit, so that no end of the app can bring it back to be sent again.
            if case .text = event.content, !story { keepTyped(nil, in: .direct(peer)) }
        }
        return id
    }

    mutating func receiveChat(_ packet: Packet, from peer: UUID, deliveryID: UUID, relayExpiry: Int64?,
                              now: Int64, confirmationsOnly: Bool = false, readyGroups: Set<UUID> = []) throws -> Bool {
        let me = try enrolled().card
        guard let contact = contacts[peer], !contact.changed,
              contact.isFriend || hasGroupPeer(peer, in: readyGroups, now: now),
              try checkIdentity(packet, from: peer) else {
            return false
        }
        let engine = SignalEngine(id: me.id, records: records, pins: [peer: contact.card.identityKey])
        let bytes = try engine.open(packet, from: peer)
        // Someone who isn't a friend only shares a group with this phone. What may count once they are one
        // waits, and so does what they sent to the group, which isn't direct.
        let refusal: Error? = if relayExpiry == nil || confirmationsOnly || !refusesDirect(from: peer, now: now) {
            nil
        } else if mayStillAccept(bytes, from: contact.card) || isForGroup(bytes) {
            MismatchedPacket()
        } else {
            UnusablePacket(records: try engine.records())
        }
        // A friend's request can arrive after its invitation was cancelled.
        guard !FriendControl.hasPrefix(bytes) else {
            if let refusal { throw refusal }
            return false
        }
        if let opened = try engine.reading(bytes, { try SnapOpen.decode(bytes) }) {
            guard let relayExpiry, !confirmationsOnly else { return false }
            try acceptOpen(opened, from: peer, delivery: deliveryID, expiry: relayExpiry, now: now, ready: readyGroups)
            records = try engine.records()
            // One that was turned away can claim any lifetime, so go by the relay's.
            receipts[.delivery(sender: peer, id: deliveryID)] = relayExpiry
            return true
        }
        if ChatEvent.hasPrefix(bytes) {
            guard let relayExpiry, !confirmationsOnly else { return false }
            // This build will never read one it can't decode, so that is finished with too.
            if let event = try? ChatEvent.decode(bytes),
               event.thread != .direct(peer) || !discardsDirect(from: peer, now: now) {
                guard try acceptEvent(event, from: peer, delivery: deliveryID,
                                      expiry: relayExpiry, now: now, ready: readyGroups) else { return false }
            }
            records = try engine.records()
            receipts[.delivery(sender: peer, id: deliveryID)] = relayExpiry // As above.
            return true
        }
        // A group-only session grants no authority to chat or verify directly.
        guard contact.isFriend, confirmationsOnly || contact.canSend || contact.canConfirm else {
            guard let relayExpiry, discardsDirect(from: peer, now: now) else {
                if let refusal { throw refusal }
                return false
            }
            records = try engine.records()
            receipts[.delivery(sender: peer, id: deliveryID)] = relayExpiry
            return true
        }
        let (chat, event) = try engine.reading(bytes) {
            let chat = try JSONDecoder().decode(ChatPacket.self, from: bytes)
            return (chat, try chat.event(from: contact.card, to: me, delivery: deliveryID,
                                         relayExpiry: relayExpiry ?? chat.expiresAt, now: now))
        }
        if let event {
            // Discard this engine's speculative session until a confirmation unlocks the packet.
            guard !confirmationsOnly, contact.canSend else { return false }
            let id = UUID()
            record(event.content, id: id, peer: peer, issuedAt: chat.issuedAt,
                   outgoing: false, policy: event.policy, message: chat.deliveryID, reply: chat.reply, story: chat.story == true)
            noteDelivered(id, now: now)
        } else {
            contacts[peer]?.remoteVerified = true
        }
        adopt(chat.name, from: peer, now: now)
        records = try engine.records()
        receipts[.delivery(sender: peer, id: deliveryID)] = chat.expiresAt
        return true
    }
}
