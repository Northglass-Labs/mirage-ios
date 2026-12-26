import Foundation
import SignalKit

struct FriendDelivery: Codable, Equatable, Sendable {
    let owner: Card
    let peer: Card
    let peerGeneration: UUID
    let requestID: UUID
    let deliveryID: UUID
    let expiresAt: Int64
    let packet: Packet
    let isAcknowledgement: Bool?
    /// Whether the other phone may show a notification.
    var alerts: Bool?
    /// Set when their inbox was full.
    var retry: VideoRetry?
}

/// This immutable transcript is repeated inside every Signal message. Neither
/// local invitation IDs nor local suspension generations cross the wire.
struct FriendBinding: Codable, Equatable, Sendable {
    let id: UUID
    let issuer: Card
    let requester: Card
    let challengeDigest: Data
    let issuedAt: Int64
    let expiresAt: Int64

    func matches(_ invite: FriendInvite) -> Bool {
        issuer == invite.issuer && challengeDigest == invite.challengeDigest
            && issuedAt == invite.issuedAt && expiresAt == invite.expiresAt
    }
}

extension FriendBinding {
    init(_ request: PendingFriendRequest) {
        self.init(id: request.id, issuer: request.issuer, requester: request.requester,
                  challengeDigest: request.challengeDigest, issuedAt: request.issuedAt, expiresAt: request.expiresAt)
    }
}

struct FriendControl: Codable, Sendable {
    enum Action: Codable, Sendable {
        /// `named` is when they chose the name. Builds before 10 leave it out, and then the other phone
        /// knows that this one would take the news of an acceptance for a new request.
        case request(challenge: Data, name: String, named: Int64? = nil)
        case accept(name: Username? = nil)
        case decline
        case acknowledgement(acceptanceID: UUID)
    }

    let binding: FriendBinding
    let deliveryID: UUID
    let expiresAt: Int64
    let action: Action

    var isAcknowledgement: Bool {
        if case .acknowledgement = action { return true }
        return false
    }

    // Disjoint from all JSON chat, group and photo descriptors, including a
    // malicious object with fields for two protocols.
    private static let prefix = Data("mirage-friend-v1\0".utf8)

    func encode() throws -> Data {
        try Self.prefix + JSONEncoder().encode(self)
    }

    static func hasPrefix(_ bytes: Data) -> Bool { bytes.starts(with: prefix) }

    static func decode(_ bytes: Data) -> Self? {
        guard hasPrefix(bytes) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: bytes.dropFirst(prefix.count))
    }

    func valid(from sender: Card, to recipient: Card, delivery: UUID, relayExpiry: Int64, now: Int64) -> Bool {
        // Requests end with the link. Responses and their acknowledgements
        // share one 24-hour window starting at the issuer's decision.
        guard deliveryID == delivery, sender.id != recipient.id, sender.identityKey != recipient.identityKey,
              binding.challengeDigest.count == 32, expiresAt >= FriendLink.lifetime else { return false }
        let start = expiresAt - FriendLink.lifetime
        guard ChatPacket.validWindow(issuedAt: start, expiresAt: expiresAt, relayExpiry: relayExpiry, now: now),
              start >= binding.issuedAt,
              FriendLink.validWindow(issuedAt: binding.issuedAt, expiresAt: binding.expiresAt, now: start)
        else { return false }
        switch action {
        case .request:
            return binding.requester == sender && binding.issuer == recipient && expiresAt == binding.expiresAt
        case .accept, .decline:
            return binding.issuer == sender && binding.requester == recipient
        case .acknowledgement:
            return binding.requester == sender && binding.issuer == recipient
        }
    }
}

extension Exchange {
    // Run after known inbox deliveries. A reply may have retired an earlier
    // packet, or queued a confirmation that should leave in this same sync.
    func syncFriendControls(account: Account, clock: SyncTime) async throws {
        let queue = try await vault.transaction { state in
            guard state.isCurrentAccount(account) else { throw Pairing.Failure.identityChanged }
            state.pruneFriendLinks(now: clock.milliseconds)
            state.answerKnownOffers(now: clock.milliseconds)
            return state.friendOutbox.values.sorted {
                let left = state.opensChat($0), right = state.opensChat($1)
                return left == right ? $0.expiresAt < $1.expiresAt : left
            }
        }
        let client = relay.authenticated(account)
        var failure: Error?
        for item in queue {
            try Task.checkCancellation()
            do {
                let (ready, alerts) = try await vault.inspect { state, _ in
                    (state.isCurrentAccount(account) && state.canUploadFriend(item, now: clock.milliseconds)
                        && item.retry?.isOver(at: clock.milliseconds) != false
                        && (state.opensChat(item) || !state.awaitsFriendConfirmation(item.peer.id)),
                     item.alerts ?? (state.pendingFriendRequests?[item.requestID]?.requester == account.card))
                }
                guard ready else { continue }
                let envelope = Envelope(deliveryID: item.deliveryID.relayID, recipient: item.peer.id.relayID,
                                        expiresAt: item.expiresAt, kind: item.packet.kind, packet: item.packet.bytes,
                                        attachmentID: nil, ciphertext: nil, sender: nil,
                                        alert: alerts ? true : nil)
                let rejected: Bool
                do {
                    _ = try await client.post(.send, envelope, as: Empty.self)
                    rejected = false
                } catch Relay.Failure.status(let code) where [400, 409, 413].contains(code) {
                    rejected = true
                } catch Relay.Failure.status(429) {
                    // Their inbox is full. That says nothing about the connection.
                    try await vault.transaction { state in
                        guard state.isCurrentAccount(account), state.friendOutbox[item.deliveryID] == item else { return }
                        state.friendOutbox[item.deliveryID]?.retry.backOff(now: clock.milliseconds)
                    }
                    continue
                }
                try await vault.transaction { state in
                    guard state.isCurrentAccount(account), state.friendOutbox[item.deliveryID] == item else { return }
                    state.finishFriendDelivery(item, uploaded: !rejected, now: clock.milliseconds)
                    if rejected {
                        state.pendingFriendRequests?[item.requestID] = nil
                        state.friendWaits?[item.requestID] = nil
                    }
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
}
