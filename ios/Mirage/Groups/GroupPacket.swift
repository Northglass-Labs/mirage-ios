import Foundation
import SignalKit

enum GroupContent: Sendable {
    case text(String, reply: ItemReference? = nil)
    case photo(SealedPhoto, seconds: Int?, retention: Retention)
    case timer(ChatDuration)

    var ciphertext: Data? {
        if case let .photo(image, _, _) = self { return image.ciphertext }
        return nil
    }
}

// Only encoded inside Signal. Nesting the routing context keeps the wire shape
// disjoint from direct messages, introductions and verification controls.
struct GroupPacket: Codable, Sendable {
    enum Payload: Codable, Sendable {
        case text(String, ChatPolicy)
        case photo(Snap)
    }

    let version: Int
    let context: GroupMessageContext
    let deliveryID: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let payload: Payload
    /// What a text answers. Earlier builds leave it out and ignore it.
    var reply: ItemReference?
    /// The group's icon as the sender knows it, for anyone who missed a change.
    var icon: GroupEmoji?
    var name: Username?

    func validate(expected: GroupMessageContext, receipt: GroupReceipt, envelope: Envelope,
                  now: Int64) throws -> (ChatItem.Content, ChatPolicy?, Snap?) {
        guard version == 1, ChatPacket.lastsOneDay(issuedAt: issuedAt, expiresAt: expiresAt)
        else { throw Relay.Failure.invalidResponse }
        guard context == expected, deliveryID == receipt.deliveryID, expiresAt == receipt.expiresAt,
              try ChatPacket.checkWindow(issuedAt: issuedAt, expiresAt: expiresAt,
                                         relayExpiry: envelope.expiresAt, now: now)
        else { throw MismatchedPacket() }
        switch payload {
        case let .text(text, policy):
            guard ChatPacket.isValidText(text), policy.revision != 0 || policy == .initial
            else { throw Relay.Failure.invalidResponse }
            guard envelope.ciphertext == nil, envelope.attachmentID == nil, receipt.expectedPolicy == PolicyStamp(policy)
            else { throw MismatchedPacket() }
            return (.text(text), policy, nil)
        case let .photo(snap):
            guard snap.groupID == context.groupID, snap.senderID == context.sender.id, snap.recipientID == context.owner.id,
                  snap.messageID == context.messageID, snap.issuedAt == issuedAt, snap.expiresAt == expiresAt
            else { throw Snap.Failure.invalidDescriptor }
            guard snap.fits(envelope), snap.policy.map(PolicyStamp.init) == receipt.expectedPolicy
            else { throw MismatchedPacket() }
            return (.photo(retention: snap.retention, seconds: snap.seconds), snap.policy, snap)
        }
    }
}

extension LocalState {
    mutating func recordGroup(_ content: ChatItem.Content, context: GroupMessageContext, id: UUID,
                              issuedAt: Int64, policy: ChatPolicy?, photo: Snap? = nil,
                              progress: GroupProgress? = nil, verifiedSender: Contact? = nil,
                              temporaryExpiry: Date? = nil) {
        let outgoing = context.sender == context.owner
        var expiry = temporaryExpiry
        if let photo {
            attachmentIDs.insert(id)
            if !outgoing || photo.retention == .saved { inbox.append(StoredPhoto(snap: photo, assetID: id)) }
            if photo.retention != .saved { expiry = Date(timeIntervalSince1970: Double(photo.expiresAt) / 1000) }
        }
        history[id] = ChatItem(id: id, peer: context.groupID, issuedAt: issuedAt, content: content, policy: policy,
                               temporaryExpiry: expiry, status: outgoing ? .queued : nil, group: context,
                               senderGeneration: verifiedSender?.suspensionGeneration ?? viewingGrant(for: context),
                               progress: progress)
    }

    mutating func receiveGroup(_ envelope: Envelope, receipt: GroupReceipt, localID: UUID,
                               now: Int64, ready: Set<UUID>) throws -> Exchange.Action {
        let me = try enrolled().card, peer = receipt.sender.id
        guard envelope.group == receipt else { throw Relay.Failure.invalidResponse }
        guard let group = groups[receipt.groupID], !group.active || ready.contains(receipt.groupID)
        else { return .skip }
        if receipt.verificationPeer != nil {
            return try acceptVerification(receipt, envelope: envelope, now: now) ? .acknowledge : .skip
        }
        guard let context = try group.authorize(envelope, receipt: receipt, me: me, contact: contacts[peer], now: now),
              let contact = contacts[peer]
        else { return .deferContent }
        let packet = Packet(kind: envelope.kind, bytes: envelope.packet)
        guard try checkIdentity(packet, from: peer) else { return .skip }
        let engine = SignalEngine(id: me.id, records: records, pins: [peer: context.sender.card.identityKey])
        let bytes = try engine.open(packet, from: peer)
        let (decoded, (content, policy, photo)) = try engine.reading(bytes) {
            let decoded = try JSONDecoder().decode(GroupPacket.self, from: bytes)
            return (decoded, try decoded.validate(expected: context, receipt: receipt, envelope: envelope, now: now))
        }
        // It may fit once the group has its next timer.
        if let policy, PolicyStamp(policy) == PolicyStamp(group.roster.policy), policy != group.roster.policy {
            throw MismatchedPacket()
        }
        // An embedded historical duration governs only this copy. Only a verified
        // group-read setting may change the group policy.
        let message = Receipt.group(id: receipt.groupID, sender: receipt.sender, message: receipt.messageID)
        if receipts[message] == nil {
            recordGroup(content, context: context, id: localID, issuedAt: decoded.issuedAt, policy: policy, photo: photo,
                        verifiedSender: contact)
            if let token = photo?.openToken { rememberOpenToken(token, for: localID, from: peer) }
            if case .text = content { history[localID]?.reply = decoded.reply }
            noteDelivered(localID, now: now)
            adopt(decoded.icon, for: receipt.groupID, from: peer, now: now)
        }
        adopt(decoded.name, from: peer, now: now)
        records = try engine.records()
        receipts[message] = max(receipts[message] ?? 0, receipt.expiresAt)
        receipts[.delivery(sender: peer, id: receipt.deliveryID)] = receipt.expiresAt
        return .acknowledge
    }
}

extension GroupState {
    func authorize(_ envelope: Envelope, receipt: GroupReceipt, me: Card,
                   contact: Contact?, now: Int64) throws -> GroupMessageContext? {
        let peer = receipt.sender.id
        guard receipt.verificationPeer == nil, peer != me.id, receipt.recipient.id == me.id,
              envelope.sender == peer.relayID, envelope.recipient == me.id.relayID,
              envelope.deliveryID == receipt.deliveryID.relayID,
              receipt.expectedPolicy?.valid != false,
              try envelope.digest(sender: peer) == receipt.digest else { throw Relay.Failure.invalidResponse }
        // Only active devices can still fetch a newer setting. Historical copies
        // validate the embedded policy against the admission without promoting it.
        if active, let stamp = receipt.expectedPolicy, stamp > PolicyStamp(roster.policy) { return nil }
        guard let contact, let proof = receipt.proof(from: contact.card, to: me) else { return nil }
        let context = GroupMessageContext(groupID: proof.groupID, revision: receipt.revision,
                                          messageID: receipt.messageID, sender: proof.sender, owner: proof.recipient)
        if active, context.matches(roster) {
            return context.matches(contact) ? context : nil
        }
        guard archivedIndex(for: proof, revision: receipt.revision, now: now) != nil,
              context.matches(contact) else { return nil }
        return context
    }
}
