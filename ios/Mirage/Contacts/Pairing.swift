import CryptoKit
import Foundation
import SignalKit

enum Proof: Sendable {
    case qr(Data)
    case number(String)
}

// The user may keep a number comparison or scanner open across a sync.
struct GroupReview: Sendable, Hashable {
    let proof: GroupProof
    let generation: UUID
}

extension LocalState {
    func review(for card: Card, in group: UUID) throws -> GroupReview {
        let proof = try groupProof(for: card, in: group)
        guard let contact = contacts[card.id], pendingGroupChanges?[group] == nil else {
            throw Pairing.Failure.notReady
        }
        return GroupReview(proof: proof, generation: contact.suspensionGeneration)
    }
}

struct Pairing: Sendable {
    enum Failure: Error { case invalidInvite, linkLimit, notReady, invalidProof, identityChanged, invalidConfirmation }
    let vault: Vault
    let relay: Relay

    struct Enrollment: Codable {
        let id: String
        let invite: Data
        let credential: Data
        let identityKey: Data
    }
    struct Device: Codable { let id: String }
    struct Count: Codable { let count: Int }
    struct Publish: Codable { let keys: [PublicBundle] }

    func enroll(invite: Data) async throws -> Card {
        guard invite.count == 32 else { throw Failure.invalidInvite }
        var account = try await vault.transaction { state in
            if let account = state.account {
                guard account.invite == nil || account.invite == invite else { throw Failure.invalidInvite }
                return account
            }
            let id = UUID()
            let keys = try state.generate(20, id: id)
            let card = Card(id: id, identityKey: keys[0].identityKey)
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let account = Account(card: card, credential: secret, invite: invite, pending: keys)
            state.account = account
            return account
        }
        if let pending = account.invite {
            let request = Enrollment(id: account.card.id.uuidString.lowercased(), invite: pending,
                                     credential: account.credential, identityKey: account.card.identityKey)
            let device: Device
            do {
                device = try await relay.post(.enroll, request, as: Device.self)
            } catch Relay.Failure.status(let code) where code == 401 || code == 409 {
                // Only definitive rejection releases the pending invite. Timeouts retry unchanged.
                try await vault.transaction { state in
                    if state.account?.card.id.uuidString.lowercased() == request.id,
                       state.account?.invite == pending {
                        state.account = nil
                        state.records = SignalRecords()
                    }
                }
                throw Relay.Failure.status(code)
            }
            guard device.id == request.id else { throw Relay.Failure.invalidResponse }
            account = try await vault.transaction { state in
                guard var current = state.account, current.card.id.uuidString.lowercased() == device.id else {
                    throw Failure.notReady
                }
                current.invite = nil
                state.account = current
                return current
            }
        }
        try await publish(account)
        return account.card
    }

    private func publish(_ account: Account) async throws {
        guard !account.pending.isEmpty else { return }
        _ = try await relay.authenticated(account).post(.publish, Publish(keys: account.pending), as: Empty.self)
        try await vault.transaction { state in
            if state.account?.pending == account.pending { state.account?.pending = [] }
        }
    }

    func replenish() async throws {
        let account = try await vault.transaction { try $0.enrolled() }
        if !account.pending.isEmpty { return try await publish(account) }
        let result = try await relay.authenticated(account).post(.count, Empty(), as: Count.self)
        guard (0...100).contains(result.count) else { throw Relay.Failure.invalidResponse }
        guard result.count < 5 else { return }
        let next = try await vault.transaction { state in
            var current = try state.enrolled()
            guard current.pending.isEmpty, current.card == account.card,
                  current.generation == account.generation else { return current }
            current.pending = try state.generate(20 - result.count, id: current.card.id)
            current.generation += 1
            state.account = current
            return current
        }
        try await publish(next)
    }

    func previewLink(_ url: URL, now: Int64) async throws -> FriendLink {
        try await vault.inspect { state, _ in
            let link = try FriendLink.parse(url, origin: relay.base, now: now)
            _ = try state.alreadyRequested(link, now: now)
            return link
        }
    }

    func issueLink(now: Int64) async throws -> URL {
        try await issueLink(now: now, label: nil)
    }

    func issueLink(now: Int64, label: String?) async throws -> URL {
        let name = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard name.utf8.count <= 4_096, name.count <= 45 else { throw Failure.invalidInvite }
        return try await vault.transaction { state in
            let issuer = try state.enrolled().card
            state.pruneFriendLinks(now: now)
            guard (state.friendInvites?.count ?? 0) < 8 else { throw Failure.linkLimit }
            let link = try FriendLink(issuer: issuer, now: now)
            let invite = FriendInvite(id: UUID(), issuer: issuer, challengeDigest: link.challengeDigest,
                                      issuedAt: link.issuedAt, expiresAt: link.expiresAt,
                                      label: name.isEmpty ? nil : name)
            if state.friendInvites == nil { state.friendInvites = [:] }
            state.friendInvites?[invite.id] = invite
            return try link.url(origin: relay.base)
        }
    }

    func cancelLink(id: UUID, now: Int64) async throws {
        try await vault.transaction { state in
            _ = try state.enrolled()
            state.friendInvites?[id] = nil
            state.pruneFriendLinks(now: now)
        }
    }

    func fingerprint(for card: Card, review: GroupReview? = nil) async throws -> FingerprintView {
        try await vault.transaction { state in
            if let review, try state.review(for: card, in: review.proof.groupID) != review {
                throw Failure.identityChanged
            }
            return try state.fingerprint(for: card)
        }
    }

    func addFriend(_ card: Card, name: String) async throws {
        try await vault.transaction { state in
            _ = try state.fingerprint(for: card)
            state.contacts[card.id]?.isFriend = true
            if state.friendNames == nil { state.friendNames = [:] }
            state.friendNames?[card.id] = name
        }
    }

    func verify(_ card: Card, proof: Proof) async throws {
        try await verify(card, proof: proof, group: nil)
    }

    func verify(_ card: Card, proof: Proof, in group: UUID, review: GroupReview? = nil) async throws {
        try await verify(card, proof: proof, group: group, review: review)
    }

    private func verify(_ card: Card, proof: Proof, group: UUID?, review: GroupReview? = nil) async throws {
        let (account, view, scope, generation, established) = try await vault.transaction { state in
            if let group, let review, try state.review(for: card, in: group) != review {
                throw Failure.identityChanged
            }
            let scope = try group.map { try state.groupProof(for: card, in: $0) }
            let view = try state.fingerprint(for: card)
            guard let contact = state.contacts[card.id] else { throw Failure.identityChanged }
            return (try state.enrolled(), view, scope, contact.suspensionGeneration, state.records.hasSession(with: card.id))
        }
        switch proof {
        case .qr(let bytes):
            guard (try? view.matches(bytes)) == true else { throw Failure.invalidProof }
        case .number(let number):
            guard number == view.number else { throw Failure.invalidProof }
        }
        let target = Device(id: card.id.uuidString.lowercased())
        let bundle = established ? nil : try await relay.authenticated(account).post(.claim, target, as: PublicBundle.self)
        let queued = try await vault.transaction { state in
            guard var contact = state.contacts[card.id], contact.card == card,
                  contact.suspensionGeneration == generation,
                  try state.enrolled().card == account.card else { throw Failure.identityChanged }
            if let scope, try state.groupProof(for: card, in: scope.groupID) != scope {
                throw Failure.identityChanged
            }
            if let bundle, try !state.validateClaim(bundle, for: card) { return false }
            let engine = SignalEngine(id: account.card.id, records: state.records, pins: [card.id: card.identityKey])
            if !state.records.hasSession(with: card.id) {
                guard let bundle else { throw Failure.identityChanged }
                try engine.establish(bundle)
            }
            contact.changed = false
            if let scope {
                state.contacts[card.id] = contact
                try state.queueGroupConfirmation(scope, using: engine)
            } else {
                contact.isFriend = true
                contact.localVerified = true
                state.contacts[card.id] = contact
                try state.queueConfirmation(to: card, using: engine)
            }
            return true
        }
        if !queued { throw Failure.identityChanged }
    }

    func resend(_ card: Card) async throws {
        try await resend(card, group: nil)
    }

    func resend(_ card: Card, in group: UUID, review: GroupReview? = nil) async throws {
        try await resend(card, group: group, review: review)
    }

    private func resend(_ card: Card, group: UUID?, review: GroupReview? = nil) async throws {
        try await vault.transaction { state in
            guard let contact = state.contacts[card.id], contact.card == card,
                  !contact.changed, state.records.hasSession(with: card.id) else {
                throw Failure.identityChanged
            }
            let engine = SignalEngine(id: try state.enrolled().card.id, records: state.records,
                                      pins: [card.id: card.identityKey])
            if let group {
                if let review, try state.review(for: card, in: group) != review {
                    throw Failure.identityChanged
                }
                let proof = try state.groupProof(for: card, in: group)
                guard state.groups[group]?.proofs.contains(proof) == true else { throw Failure.identityChanged }
                try state.queueGroupConfirmation(proof, using: engine)
            } else {
                guard contact.canConfirm else { throw Failure.identityChanged }
                try state.queueConfirmation(to: card, using: engine)
            }
        }
    }
}

extension LocalState {
    func enrolled() throws -> Account {
        guard let account, account.invite == nil else { throw Pairing.Failure.notReady }
        return account
    }

    fileprivate mutating func queueConfirmation(to card: Card, using engine: SignalEngine) throws {
        try queueChat(.confirmation(senderKey: enrolled().card.identityKey, recipientKey: card.identityKey),
                      to: card.id, using: engine)
    }

    fileprivate mutating func generate(_ count: Int, id: UUID) throws -> [PublicBundle] {
        let engine = SignalEngine(id: id, records: records, pins: [:])
        let keys = try (0..<count).map { _ in try engine.bootstrap() }
        records = try engine.records()
        return keys
    }

    fileprivate mutating func fingerprint(for card: Card) throws -> FingerprintView {
        let engine = SignalEngine(id: try enrolled().card.id, records: records, pins: [:])
        let view = try engine.fingerprint(for: card.id, key: card.identityKey)
        observe(card)
        return view
    }

    mutating func observe(_ card: Card) {
        if let existing = contacts[card.id] {
            guard existing.card != card else { return }
            suspend(card.id)
            contacts[card.id] = Contact(card: card, isFriend: existing.isFriend, changed: true)
        } else {
            contacts[card.id] = Contact(card: card)
        }
    }

    mutating func suspend(_ peer: UUID) {
        guard let contact = contacts[peer] else { return }
        for item in contact.outbox where !item.isConfirmation { finish(item, peer: peer, status: .failed) }
        contacts[peer] = Contact(card: contact.card, isFriend: contact.isFriend, changed: true)
        clearFriendControls(for: peer)
        clearGroupTrust(for: peer)
        records.forgetSession(with: peer)
    }

    /// Both pairing paths require the same authenticated owner and exact
    /// pinned key. Commit a suspension on mismatch before reporting failure.
    mutating func validateClaim(_ bundle: PublicBundle, for card: Card) throws -> Bool {
        guard bundle.owner == card.id.uuidString.lowercased() else { throw Relay.Failure.invalidResponse }
        guard bundle.identityKey == card.identityKey else {
            suspend(card.id)
            return false
        }
        guard bundle.oneTimeID == bundle.signed.id, bundle.oneTimeID == bundle.kyber.id,
              (1...16383).contains(bundle.registrationID) else { throw Relay.Failure.invalidResponse }
        return true
    }

    /// Return false (do not throw) so the caller commits the changed-key warning.
    mutating func checkIdentity(_ packet: Packet, from peer: UUID) throws -> Bool {
        guard let contact = contacts[peer] else { return false }
        if let key = try SignalEngine.presentedKey(packet), key != contact.card.identityKey {
            suspend(peer)
            return false
        }
        return true
    }

    @discardableResult
    mutating func receiveConfirmation(_ packet: Packet, from peer: UUID, deliveryID: UUID,
                                      relayExpiry: Int64? = nil,
                                      now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> Bool {
        try receiveChat(packet, from: peer, deliveryID: deliveryID, relayExpiry: relayExpiry,
                        now: now, confirmationsOnly: true)
    }
}
