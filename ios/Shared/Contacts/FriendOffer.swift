import CryptoKit
import Foundation

/// Asks a group member to be friends, over the connection that the two phones already have. It stands in
/// for a friend link, so what follows is the same: a review, an answer and its confirmation.
struct FriendOffer: Codable, Equatable, Sendable {
    /// Their clock may be behind this one by as much as chat allows.
    static let slack: Int64 = 300_000

    let id: UUID
    let issuedAt: Int64
    let name: Username

    /// Takes the place of a link's challenge in the answer.
    var digest: Data {
        Data(SHA256.hash(data: Data("mirage-friend-offer-v1\0".utf8) + withUnsafeBytes(of: id.uuid) { Data($0) }))
    }

    /// Nil unless it can still be answered.
    func expiry(now: Int64) -> Int64? {
        guard (0...now + Self.slack).contains(issuedAt), FriendLink.isValidName(name.name) else { return nil }
        let end = issuedAt + FriendLink.lifetime
        return end > now ? end : nil
    }
}

extension LocalState {
    /// Builds before 10 don't understand an offer. Those builds never say what they are called either.
    func takesOffers(_ peer: UUID) -> Bool { (usernames?[peer]?.at ?? 0) > Username.hearsay }

    /// This phone asked them, with a link or in a group, and could still get a yes.
    func hasAsked(_ card: Card, now: Int64) -> Bool {
        pendingFriendRequests?.values.contains { $0.inviteID == nil && $0.issuer == card && $0.expiresAt > now } == true
    }

    /// This phone asked them in a group, so its owner has already said yes.
    func hasOffered(to card: Card) -> Bool {
        pendingFriendRequests?.values.contains { $0.group != nil && $0.issuer == card } == true
    }

    /// What they asked this phone, to be decided here.
    private func question(from card: Card, now: Int64) -> PendingFriendRequest? {
        pendingFriendRequests?.values.first { $0.reviewID != nil && $0.requester == card && $0.expiresAt > now }
    }

    mutating func offerFriendship(to peer: UUID, in group: UUID, now: Int64) throws {
        let me = try enrolled().card
        guard let username, let contact = contacts[peer], canMessage(peer, in: .group(group))
        else { throw Pairing.Failure.notReady }
        guard !contact.canSend, !hasAsked(contact.card, now: now) else { return }
        // They asked first, so this is a yes.
        if let review = question(from: contact.card, now: now)?.reviewID {
            return try decideFriendRequest(review, approve: true, now: now)
        }
        guard takesOffers(peer) else { throw Pairing.Failure.notReady }
        let offer = FriendOffer(id: UUID(), issuedAt: now - FriendOffer.slack, name: username)
        guard let end = offer.expiry(now: now) else { throw Pairing.Failure.notReady }
        store(PendingFriendRequest(id: offer.id, inviteID: nil, issuer: contact.card, requester: me,
                                   peerGeneration: contact.suspensionGeneration, challengeDigest: offer.digest,
                                   issuedAt: offer.issuedAt, expiresAt: end, name: username.name, named: username.at,
                                   group: group), pin: contact)
        if pendingEvents == nil { pendingEvents = [:] }
        pendingEvents?["offer/\(peer.relayID)"] = PendingEvent(
            peer: peer, generation: contact.suspensionGeneration, thread: .group(group), kind: .friendOffer(offer),
            deliveryID: UUID(), expiresAt: now + Snap.lifetimeMilliseconds)
    }

    /// Only for a member of that group.
    mutating func review(_ offer: FriendOffer, from peer: UUID, in group: UUID, now: Int64) {
        guard let me = try? enrolled().card, let contact = contacts[peer], let end = offer.expiry(now: now),
              receipts[.friendRequest(id: offer.id)] == nil, pendingFriendRequests?[offer.id] == nil,
              friendWaits?[offer.id] == nil else { return }
        adopt(offer.name, from: peer, now: now)
        if let old = question(from: contact.card, now: now) {
            // One that came through a link is already waiting for the same decision.
            guard old.group != nil, let review = old.reviewID else { return }
            pendingFriendRequests?[old.id] = nil
            friendInvites?[review] = nil
        }
        let invite = FriendInvite(id: UUID(), issuer: me, challengeDigest: offer.digest, issuedAt: offer.issuedAt,
                                  expiresAt: end, label: nil, group: group)
        if friendInvites == nil { friendInvites = [:] }
        friendInvites?[invite.id] = invite
        store(PendingFriendRequest(id: offer.id, inviteID: invite.id, issuer: me, requester: contact.card,
                                   peerGeneration: contact.suspensionGeneration, challengeDigest: offer.digest,
                                   issuedAt: offer.issuedAt, expiresAt: end, name: offer.name.name, named: offer.name.at,
                                   group: group), pin: contact)
    }

    /// Both asked, or this phone already has them as a friend. Neither is a question for its owner.
    mutating func answerKnownOffers(now: Int64) {
        for request in (pendingFriendRequests ?? [:]).values {
            guard let review = request.reviewID, let contact = contacts[request.requester.id],
                  request.group == nil ? hasOffered(to: contact.card) : contact.canSend || hasAsked(contact.card, now: now)
            else { continue }
            // Whatever stands in the way leaves it for the owner to decide.
            try? decideFriendRequest(review, approve: true, now: now)
        }
    }
}
