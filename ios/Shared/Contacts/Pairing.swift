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
        let credential: Data
        let identityKey: Data
    }
    struct Device: Codable { let id: String }
    struct Count: Codable { let count: Int }
    /// Without `lastResort`, or with it and no keys. An older relay refuses both together.
    struct Publish: Codable {
        let keys: [PublicBundle]
        var lastResort: PublicBundle?
    }
    fileprivate struct LastResortClaim: Encodable {
        let id: String
        let lastResort = true
    }

    func enroll() async throws -> Card {
        let account = try await vault.transaction { state in
            if let account = state.account { return account }
            let id = UUID()
            let keys = try state.generate(20, id: id)
            let card = Card(id: id, identityKey: keys[0].identityKey)
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let account = Account(card: card, credential: secret, enrollmentPending: true, pending: keys)
            state.account = account
            return account
        }
        let active = account.enrollmentPending ? try await register(account) : account
        try await publish(active)
        return active.card
    }

    private func register(_ account: Account) async throws -> Account {
        let request = Enrollment(id: account.card.id.uuidString.lowercased(),
                                 credential: account.credential, identityKey: account.card.identityKey)
        do {
            let device = try await relay.post(.enroll, request, as: Device.self)
            guard device.id == request.id else { throw Relay.Failure.invalidResponse }
        } catch Relay.Failure.status(409) {
            // Only a conflicting ID needs a new identity. Never reset a
            // replacement or an account completed by a concurrent retry.
            try await vault.transaction { state in
                guard state.account == account else { return }
                state.account = nil
                state.records = SignalRecords()
            }
            throw Relay.Failure.status(409)
        }
        return try await vault.transaction { state in
            guard state.account == account else { throw Failure.notReady }
            state.account?.enrollmentPending = false
            return try state.enrolled()
        }
    }

    private func publish(_ account: Account) async throws {
        guard !account.pending.isEmpty else { return }
        _ = try await relay.authenticated(account).post(.publish, Publish(keys: account.pending), as: Empty.self)
        try await vault.transaction { state in
            if state.account == account { state.account?.pending = [] }
        }
    }

    /// Without `counting`, this only publishes what an earlier try couldn't, and a last-resort bundle if one is due.
    /// Returns what went wrong with that one. By then the others are out, and the count was answered.
    func replenish(counting: Bool = true, clock: SyncTime) async throws -> Error? {
        let account = try await vault.transaction { state in
            state.records.dropReplacedLastResorts(now: clock.milliseconds)
            return try state.enrolled()
        }
        if !account.pending.isEmpty { try await publish(account) }
        else if counting { try await publishMore(account) }
        do { try await publishLastResort(clock: clock) } catch { return error }
        return nil
    }

    private func publishMore(_ account: Account) async throws {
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

    /// In a request of its own, so that a relay that doesn't know it still takes the others. Never before them, as
    /// the relay takes no lower ID after a higher one.
    private func publishLastResort(clock: SyncTime) async throws {
        let due = try await vault.transaction { state -> (Account, PublicBundle)? in
            let account = try state.enrolled()
            guard account.pending.isEmpty else { return nil }
            let engine = SignalEngine(id: account.card.id, records: state.records, pins: [:])
            guard let bundle = try engine.lastResort(now: clock.milliseconds) else { return nil }
            state.records = try engine.records()
            return (account, bundle)
        }
        guard let (account, bundle) = due else { return }
        let taken: Bool
        do {
            _ = try await relay.authenticated(account).post(.publish, Publish(keys: [], lastResort: bundle), as: Empty.self)
            taken = true
        } catch Relay.Failure.status(let code) where [400, 409].contains(code) { taken = false }
        try await vault.transaction { state in
            guard state.isCurrentAccount(account) else { return }
            state.records.settleLastResort(bundle, taken: taken, now: clock.milliseconds)
        }
    }

    func previewLink(_ url: URL, now: Int64) async throws -> FriendLink {
        try await vault.inspect { state, _ in
            let link = try FriendLink.parse(url, origins: [relay.base] + FriendLink.formerOrigins, now: now)
            _ = try state.alreadyRequested(link, now: now)
            return link
        }
    }

    /// The note stays on this phone.
    func issueLink(now: Int64, note: String = "") async throws -> URL {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard note.isEmpty || FriendLink.isValidName(note) else { throw Failure.invalidInvite }
        return try await vault.transaction { state in
            let issuer = try state.enrolled().card
            state.pruneFriendLinks(now: now)
            guard (state.friendInvites ?? [:]).values.count(where: { $0.group == nil }) < 8 else { throw Failure.linkLimit }
            let link = try FriendLink(issuer: issuer, username: state.username?.name, now: now)
            let invite = FriendInvite(id: UUID(), issuer: issuer, challengeDigest: link.challengeDigest,
                                      issuedAt: link.issuedAt, expiresAt: link.expiresAt,
                                      label: note.isEmpty ? nil : note)
            if state.friendInvites == nil { state.friendInvites = [:] }
            state.friendInvites?[invite.id] = invite
            // Whoever gets the link may have written too early, and their request should ring.
            state.mutedStrangers = nil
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

    /// Throws `identityChanged` if this phone knows that person by another key.
    func fingerprint(for card: Card, review: GroupReview? = nil) async throws -> FingerprintView {
        try await vault.transaction { state in
            if let review, try state.review(for: card, in: review.proof.groupID) != review {
                throw Failure.identityChanged
            }
            return try state.fingerprint(for: card)
        }
    }

    /// Takes the card that someone shows in person. Throws `identityChanged`, and changes nothing, if this phone
    /// has another key for them that isn't in doubt.
    func addFriend(_ card: Card, name: String?) async throws {
        try await vault.transaction { state in
            state.replaceDoubtfulCard(with: card)
            _ = try state.fingerprint(for: card)
            state.befriend(card.id)
            state.adopt(hearsay: name, for: card.id)
        }
    }

    func verify(_ card: Card, proof: Proof) async throws {
        try await verify(card, proof: proof, group: nil)
    }

    func verify(_ card: Card, proof: Proof, in group: UUID, review: GroupReview? = nil) async throws {
        try await verify(card, proof: proof, group: group, review: review)
    }

    private func verify(_ card: Card, proof: Proof, group: UUID?, review: GroupReview? = nil) async throws {
        let (account, view, scope, generation, needsBundle) = try await vault.transaction { state in
            if let group, let review, try state.review(for: card, in: group) != review {
                throw Failure.identityChanged
            }
            let scope = try group.map { try state.groupProof(for: card, in: $0) }
            let view = try state.fingerprint(for: card)
            guard let contact = state.contacts[card.id] else { throw Failure.identityChanged }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            // Whatever is wrong with the session, a proof that doesn't match comes first.
            let needsBundle = Result { try state.records.needsBundle(for: card.id, now: now) }
            return (try state.enrolled(), view, scope, contact.suspensionGeneration, needsBundle)
        }
        switch proof {
        case .qr(let bytes):
            guard (try? view.matches(bytes)) == true else { throw Failure.invalidProof }
        case .number(let number):
            guard number == view.number else { throw Failure.invalidProof }
        }
        let bundle = try needsBundle.get() ? try await relay.authenticated(account).claim(from: card.id) : nil
        let queued = try await vault.transaction { state in
            guard var contact = state.contacts[card.id], contact.card == card,
                  contact.suspensionGeneration == generation,
                  try state.enrolled().card == account.card else { throw Failure.identityChanged }
            if let scope, try state.groupProof(for: card, in: scope.groupID) != scope {
                throw Failure.identityChanged
            }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            if let bundle, try !state.connect(to: card, with: bundle, now: now) { return false }
            guard state.records.canSeal(for: card.id, now: now) else { throw Failure.identityChanged }
            let engine = SignalEngine(id: account.card.id, records: state.records, pins: [card.id: card.identityKey])
            contact.changed = false
            contact.compared = true
            if let scope {
                state.contacts[card.id] = contact
                try state.queueGroupConfirmation(scope, using: engine)
                // Builds before 10 want one for every group that the two share.
                for id in state.groups.keys where id != scope.groupID {
                    guard let proof = try? state.groupProof(for: card, in: id),
                          state.groups[id]?.proofs.contains(proof) == false else { continue }
                    try state.queueGroupConfirmation(proof, using: SignalEngine(id: account.card.id, records: state.records,
                                                                                pins: [card.id: card.identityKey]))
                }
            } else {
                contact.localVerified = true
                state.contacts[card.id] = contact
                state.befriend(card.id)
                try state.queueConfirmation(to: card, using: engine)
                state.tellUsername(to: [card.id])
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
        let (account, needsBundle) = try await vault.inspect { state, _ in
            _ = try state.comparison(with: card, in: group, review: review)
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            return (try state.enrolled(), try state.records.needsBundle(for: card.id, now: now))
        }
        let bundle = needsBundle ? try await relay.authenticated(account).claim(from: card.id) : nil
        let queued = try await vault.transaction { state in
            guard state.isCurrentAccount(account) else { throw Failure.identityChanged }
            let proof = try state.comparison(with: card, in: group, review: review)
            if let bundle, try !state.connect(to: card, with: bundle, now: Int64(Date().timeIntervalSince1970 * 1000)) { return false }
            let engine = SignalEngine(id: account.card.id, records: state.records, pins: [card.id: card.identityKey])
            if let proof { try state.queueGroupConfirmation(proof, using: engine) }
            else { try state.queueConfirmation(to: card, using: engine) }
            return true
        }
        if !queued { throw Failure.identityChanged }
    }
}

extension Relay {
    /// One of the bundles they have on the relay. Once no other is left, the last-resort one, which others may have
    /// been given as well. A relay from before Build 14 refuses to be asked for that even while it has others, so
    /// this asks for it only then.
    func claim(from peer: UUID) async throws -> PublicBundle {
        do { return try await post(.claim, Pairing.Device(id: peer.relayID), as: PublicBundle.self) }
        catch Failure.status(409) {
            do { return try await post(.claim, Pairing.LastResortClaim(id: peer.relayID), as: PublicBundle.self) }
            catch Failure.status(400) { throw Failure.status(409) }
        }
    }
}

extension LocalState {
    func enrolled() throws -> Account {
        guard let account, !account.enrollmentPending else { throw Pairing.Failure.notReady }
        return account
    }

    /// The comparison that can be confirmed again. Nil is the one between friends.
    fileprivate func comparison(with card: Card, in group: UUID?, review: GroupReview?) throws -> GroupProof? {
        guard let contact = contacts[card.id], contact.card == card, !contact.changed else { throw Pairing.Failure.identityChanged }
        guard let group else {
            guard contact.canConfirm else { throw Pairing.Failure.identityChanged }
            return nil
        }
        if let review, try self.review(for: card, in: group) != review { throw Pairing.Failure.identityChanged }
        let proof = try groupProof(for: card, in: group)
        guard groups[group]?.proofs.contains(proof) == true else { throw Pairing.Failure.identityChanged }
        return proof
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
        if let known = contacts[card.id], known.card != card { throw Pairing.Failure.identityChanged }
        let engine = SignalEngine(id: try enrolled().card.id, records: records, pins: [:])
        let view = try engine.fingerprint(for: card.id, key: card.identityKey)
        observe(card)
        return view
    }

    /// A key is in doubt once the contact is marked changed, and also while they aren't a friend and were never
    /// compared, wherever the key came from: a group's list, a request, or a friendship by link that has ended.
    /// If it could not be replaced, anyone who can add this phone to a group could name a person with a wrong key
    /// and keep the two apart for good. The new card is no more certain, so the contact stays marked changed until
    /// the numbers are compared.
    fileprivate mutating func replaceDoubtfulCard(with card: Card) {
        guard let known = contacts[card.id], known.card != card,
              known.changed || (!known.isFriend && !compared(with: card.id)) else { return }
        suspend(card.id)
        contacts[card.id] = Contact(card: card, isFriend: known.isFriend, changed: true)
    }

    /// Remember someone new. A group's list can come from anyone, so it says nothing about a person this phone
    /// knows already. Only their own messages can, a bundle that the relay gives out as theirs (`validateClaim`), and
    /// `replaceDoubtfulCard`.
    mutating func observe(_ card: Card) {
        guard contacts[card.id] == nil else { return }
        contacts[card.id] = Contact(card: card)
        lookAgain(at: card.id)
    }

    mutating func suspend(_ peer: UUID) {
        guard let contact = contacts[peer] else { return }
        for item in contact.outbox where !item.isConfirmation { finish(item, peer: peer, status: .failed) }
        // The next sync fails any upload that still needed its key.
        for (id, send) in videoOutbox where send.copies.contains(where: { $0.peer.id == peer }) {
            videoOutbox[id]?.forgetKey()
        }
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

    /// Begin a new session with a bundle of theirs, unless they have got through meanwhile. Like `validateClaim`,
    /// return false if the bundle has another key, so that the caller commits the warning.
    mutating func connect(to card: Card, with bundle: PublicBundle, now: Int64) throws -> Bool {
        guard try validateClaim(bundle, for: card) else { return false }
        guard !records.canSeal(for: card.id, now: now) else { return true }
        let engine = SignalEngine(id: try enrolled().card.id, records: records, pins: [card.id: card.identityKey])
        try engine.establish(bundle, now: now)
        records = try engine.records()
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
