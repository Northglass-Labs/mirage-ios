import Foundation
import SignalKit

/// Only the Signal ciphertext crosses the relay. The type and both parties are authenticated.
struct ChatPacket: Codable, Sendable {
    enum Payload: Codable, Sendable {
        case confirmation(senderKey: Data, recipientKey: Data)
        case text(body: String, policy: ChatPolicy)
        case setting(policy: ChatPolicy)
    }

    enum Failure: Error { case invalidDescriptor, invalidText, invalidPolicy }

    let version: Int
    let deliveryID: UUID
    let senderID: UUID
    let recipientID: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let payload: Payload

    static func isValidText(_ body: String) -> Bool {
        body.utf8.count <= 4_096 && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // The relay caps a fast sender's deadline at 24 hours from admission.
    static func validWindow(issuedAt: Int64, expiresAt: Int64, relayExpiry: Int64, now: Int64) -> Bool {
        now >= 0 && issuedAt >= 0 && issuedAt - 300_000 <= now && expiresAt > issuedAt
            && expiresAt - issuedAt == Snap.lifetimeMilliseconds
            && relayExpiry > now && relayExpiry <= expiresAt && relayExpiry >= expiresAt - 300_000
    }

    /// A valid confirmation has no history event.
    func event(from sender: Card, to recipient: Card, delivery: UUID, relayExpiry: Int64,
               now: Int64) throws -> (content: ChatItem.Content, policy: ChatPolicy)? {
        guard version == 1, deliveryID == delivery, senderID == sender.id, recipientID == recipient.id,
              senderID != recipientID, Self.validWindow(issuedAt: issuedAt, expiresAt: expiresAt,
                                                        relayExpiry: relayExpiry, now: now) else {
            throw Failure.invalidDescriptor
        }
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
    mutating func queueChat(_ payload: ChatPacket.Payload, to peer: UUID, using engine: SignalEngine) throws -> UUID {
        let me = try enrolled().card
        guard let contact = contacts[peer], contact.canConfirm || contact.canSend else {
            throw Pairing.Failure.notReady
        }
        let id = UUID(), now = Int64(Date().timeIntervalSince1970 * 1000)
        let chat = ChatPacket(version: 1, deliveryID: id, senderID: me.id, recipientID: peer,
                              issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds, payload: payload)
        let event = try chat.event(from: me, to: contact.card, delivery: id, relayExpiry: chat.expiresAt, now: now)
        guard event == nil ? contact.canConfirm : contact.canSend else { throw Pairing.Failure.notReady }
        let packet = try engine.seal(JSONEncoder().encode(chat), to: peer)
        records = try engine.records()
        contacts[peer]?.outbox.append(Outgoing(deliveryID: id, expiresAt: chat.expiresAt, packet: packet,
                                               attachmentID: nil, isConfirmation: event == nil))
        if let event {
            record(event.content, id: id, peer: peer, issuedAt: now, outgoing: true, policy: event.policy)
            statuses[id] = SendRecord(recipient: peer, issuedAt: now, status: .queued)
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
        // A friend's request can arrive after its invitation was cancelled.
        guard !FriendControl.hasPrefix(bytes) else { return false }
        if let opened = try SnapOpen.decode(bytes) {
            guard let relayExpiry, !confirmationsOnly,
                  try acceptOpen(opened, from: peer, delivery: deliveryID,
                                 expiry: relayExpiry, now: now, ready: readyGroups) else { return false }
            records = try engine.records()
            receipts[.delivery(sender: peer, id: deliveryID)] = opened.expiresAt
            return true
        }
        // A group-only session grants no authority to chat or verify directly.
        guard contact.isFriend, confirmationsOnly || contact.canSend || contact.canConfirm else { return false }
        let chat = try JSONDecoder().decode(ChatPacket.self, from: bytes)
        let event = try chat.event(from: contact.card, to: me, delivery: deliveryID,
                                   relayExpiry: relayExpiry ?? chat.expiresAt, now: now)
        if let event {
            // Discard this engine's speculative session until a confirmation unlocks the packet.
            guard !confirmationsOnly, contact.canSend else { return false }
            record(event.content, id: UUID(), peer: peer, issuedAt: chat.issuedAt,
                   outgoing: false, policy: event.policy)
        } else {
            contacts[peer]?.remoteVerified = true
        }
        records = try engine.records()
        receipts[.delivery(sender: peer, id: deliveryID)] = chat.expiresAt
        return true
    }
}
