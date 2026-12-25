import CryptoKit
import Foundation
import SignalKit

// An issuer waits for an acknowledgement of an exact acceptance. A requester
// whose Add expired can still receive a timely decision, but cannot retry Add.
struct FriendWait: Codable, Equatable, Sendable {
    let binding: FriendBinding
    let peerGeneration: UUID
    let acceptanceID: UUID?
    let expiresAt: Int64
    var peer: Card { acceptanceID == nil ? binding.issuer : binding.requester }
}

private extension PendingFriendRequest {
    // The latest possible decision is the last millisecond of the link.
    var decisionDeadline: Int64 {
        min(expiresAt - 1, Int64.max - FriendLink.lifetime) + FriendLink.lifetime
    }
}

extension Pairing {
    func request(_ link: FriendLink) async throws {
        let peer = link.issuer
        let (account, pin, needsBundle, repeated) = try await vault.inspect { state, _ in
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let repeated = try state.alreadyRequested(link, now: now)
            return (try state.enrolled(), state.contacts[peer.id]?.suspensionGeneration,
                    try !repeated && state.records.needsBundle(for: peer.id, now: now), repeated)
        }
        if repeated { return }
        let bundle = needsBundle ? try await relay.authenticated(account).claim(from: peer.id) : nil
        let queued = try await vault.transaction { state in
            let current = try state.enrolled()
            guard current.card == account.card, current.credential == account.credential else {
                throw Failure.identityChanged
            }
            guard let username = state.username else { throw Failure.notReady }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            if try state.alreadyRequested(link, now: now) { return true }
            guard state.contacts[peer.id]?.suspensionGeneration == pin else { throw Failure.identityChanged }
            if let bundle, try !state.connect(to: peer, with: bundle, now: now) { return false }
            let engine = SignalEngine(id: current.card.id, records: state.records, pins: [peer.id: peer.identityKey])
            let contact = state.contacts[peer.id] ?? Contact(card: peer)
            let request = PendingFriendRequest(id: UUID(), inviteID: nil, issuer: peer, requester: current.card,
                                               peerGeneration: contact.suspensionGeneration,
                                               challengeDigest: link.challengeDigest, issuedAt: link.issuedAt,
                                               expiresAt: link.expiresAt, name: username.name, named: username.at)
            let control = FriendControl(binding: FriendBinding(request), deliveryID: UUID(), expiresAt: link.expiresAt,
                                        action: .request(challenge: link.challenge, name: username.name,
                                                         named: username.at))
            try state.queueFriendControl(control, to: contact, now: now, using: engine)
            state.store(request, pin: contact)
            state.adopt(hearsay: link.username, for: peer.id)
            state.receipts[.friendLink(issuer: peer.id, digest: link.challengeDigest)] = link.expiresAt
            return true
        }
        if !queued { throw Failure.identityChanged }
    }

    func decide(_ reviewID: UUID, approve: Bool) async throws {
        // This phone may have asked them long ago. If they never answered that, their request doesn't always replace
        // the session it began, and nothing can be sealed on that one any more.
        let (account, peer) = try await vault.inspect { state, _ in
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let peer = try state.decision(reviewID, approve: approve, now: now).recipient?.card
            return (try state.enrolled(), try peer.flatMap { try state.records.needsBundle(for: $0.id, now: now) ? $0 : nil })
        }
        guard let peer else {
            return try await vault.transaction { state in
                try state.decideFriendRequest(reviewID, approve: approve, now: Int64(Date().timeIntervalSince1970 * 1000))
            }
        }
        let bundle = try await relay.authenticated(account).claim(from: peer.id)
        let decided = try await vault.transaction { state in
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            guard state.isCurrentAccount(account),
                  try state.decision(reviewID, approve: approve, now: now).recipient?.card == peer else {
                throw Failure.identityChanged
            }
            guard try state.connect(to: peer, with: bundle, now: now) else { return false }
            try state.decideFriendRequest(reviewID, approve: approve, now: now)
            return true
        }
        if !decided { throw Failure.identityChanged }
    }
}

extension LocalState {
    func alreadyRequested(_ link: FriendLink, now: Int64) throws -> Bool {
        let me = try enrolled().card, peer = link.issuer
        guard peer.id != me.id, peer.identityKey != me.identityKey,
              FriendLink.validWindow(issuedAt: link.issuedAt, expiresAt: link.expiresAt, now: now)
        else { throw Pairing.Failure.invalidInvite }
        if let pin = contacts[peer.id] {
            guard pin.card == peer, !pin.changed else { throw Pairing.Failure.identityChanged }
        } else if records.hasSession(with: peer.id) {
            throw Pairing.Failure.identityChanged
        }
        if pendingFriendRequests?.values.contains(where: {
            $0.issuer == peer && $0.requester == me && $0.challengeDigest == link.challengeDigest
        }) == true { return true }
        guard receipts[.friendLink(issuer: peer.id, digest: link.challengeDigest)] == nil else {
            throw Pairing.Failure.invalidInvite
        }
        return false
    }

    mutating func store(_ request: PendingFriendRequest, pin: Contact) {
        contacts[pin.card.id] = pin
        if pendingFriendRequests == nil { pendingFriendRequests = [:] }
        pendingFriendRequests?[request.id] = request
        // Deduplicate the wire ID only within its bounded delivery window.
        receipts[.friendRequest(id: request.id)] = request.decisionDeadline
    }

    private mutating func wait(for request: PendingFriendRequest, acceptance: UUID?, until end: Int64) {
        if friendWaits == nil { friendWaits = [:] }
        friendWaits?[request.id] = FriendWait(binding: FriendBinding(request), peerGeneration: request.peerGeneration,
                                              acceptanceID: acceptance, expiresAt: end)
    }

    fileprivate mutating func queueFriendControl(_ control: FriendControl, to contact: Contact, now: Int64,
                                                alerts: Bool? = nil, using engine: SignalEngine) throws {
        let packet = try engine.seal(control.encode(), to: contact.card.id, now: now)
        let delivery = FriendDelivery(owner: try enrolled().card, peer: contact.card,
                                      peerGeneration: contact.suspensionGeneration, requestID: control.binding.id,
                                      deliveryID: control.deliveryID, expiresAt: control.expiresAt, packet: packet,
                                      isAcknowledgement: control.isAcknowledgement, alerts: alerts)
        records = try engine.records()
        friendOutbox[delivery.deliveryID] = delivery
    }

    /// What this decides, and whoever hears of it. Fails if it can't be decided any more.
    fileprivate func decision(_ reviewID: UUID, approve: Bool, now: Int64) throws
        -> (request: PendingFriendRequest, recipient: Contact?) {
        let me = try enrolled().card
        guard let invite = friendInvites?[reviewID], invite.id == reviewID,
              let request = pendingFriendRequests?.values.first(where: { $0.reviewID == reviewID }),
              request.issuer == me, FriendBinding(request).matches(invite),
              now >= request.issuedAt, now <= Int64.max - FriendLink.lifetime,
              FriendLink.validWindow(issuedAt: request.issuedAt, expiresAt: request.expiresAt, now: now)
        else { throw Pairing.Failure.invalidInvite }
        // Someone from a group sees them again there, so they aren't told about a no.
        if !approve, request.group != nil { return (request, nil) }
        guard let pin = contacts[request.requester.id], pin.card == request.requester, !pin.changed,
              pin.suspensionGeneration == request.peerGeneration else { throw Pairing.Failure.identityChanged }
        return (request, pin)
    }

    mutating func decideFriendRequest(_ reviewID: UUID, approve: Bool, now: Int64) throws {
        let me = try enrolled().card, (request, recipient) = try decision(reviewID, approve: approve, now: now)
        guard let pin = recipient else {
            pendingFriendRequests?[request.id] = nil
            friendInvites?[reviewID] = nil
            return
        }
        let peer = pin.card
        let engine = SignalEngine(id: me.id, records: records, pins: [peer.id: peer.identityKey])
        let control = FriendControl(binding: FriendBinding(request), deliveryID: UUID(),
                                    expiresAt: now + FriendLink.lifetime, action: approve ? .accept(name: username) : .decline)
        try queueFriendControl(control, to: pin, now: now, alerts: approve && request.named != nil, using: engine)
        if approve {
            wait(for: request, acceptance: control.deliveryID, until: control.expiresAt)
            // The request ends here, and it can hold the only copy of their name.
            if let named = request.named { adopt(Username(name: request.name, at: named), from: peer.id, now: now) }
            adopt(hearsay: request.name, for: peer.id)
            // An older grant stays until they confirm, in case this one never reaches them.
            if pin.linkConsent == nil { connect(pin, request: request.id) }
        }
        pendingFriendRequests?[request.id] = nil
        friendInvites?[reviewID] = nil
    }

    func isCurrentAccount(_ expected: Account) -> Bool {
        guard let active = try? enrolled() else { return false }
        return active.card == expected.card && active.credential == expected.credential
    }

    // An incoming claim under review still needs changed-key protection.
    // It alone never authorizes a new control or user content.
    func reviewingFriendRequest(from peer: UUID, now: Int64) -> Bool {
        pendingFriendRequests?.values.contains {
            $0.reviewID != nil && $0.requester.id == peer && $0.expiresAt > now
        } == true
    }

    func canUploadFriend(_ item: FriendDelivery, now: Int64) -> Bool {
        guard friendOutbox[item.deliveryID] == item, item.expiresAt > now,
              item.owner == (try? enrolled().card), let pin = contacts[item.peer.id] else { return false }
        return pin.card == item.peer && !pin.changed && pin.suspensionGeneration == item.peerGeneration
    }

    func hasOpenFriendInvite(now: Int64) -> Bool {
        friendInvites?.values.contains { invite in
            invite.issuer == (try? enrolled().card) &&
                FriendLink.validWindow(issuedAt: invite.issuedAt, expiresAt: invite.expiresAt, now: now) &&
                pendingFriendRequests?.values.contains { $0.inviteID == invite.id } != true
        } == true
    }

    func expectsFriendControl(from peer: UUID, now: Int64) -> Bool {
        guard let pin = contacts[peer], !pin.changed else { return false }
        if friendWaits?.values.contains(where: {
            $0.peer == pin.card && $0.peerGeneration == pin.suspensionGeneration && $0.expiresAt > now
        }) == true { return true }
        return pendingFriendRequests?.values.contains {
            $0.inviteID == nil && $0.issuer == pin.card && $0.peerGeneration == pin.suspensionGeneration
                && $0.decisionDeadline > now
        } == true
    }

    mutating func clearFriendControls(for peer: UUID) {
        for (id, request) in pendingFriendRequests ?? [:] where request.requester.id == peer || request.issuer.id == peer {
            if let inviteID = request.inviteID { friendInvites?[inviteID] = nil }
            pendingFriendRequests?[id] = nil
        }
        friendWaits = friendWaits?.filter { $0.value.peer.id != peer }
        friendOutbox = friendOutbox.filter { $0.value.peer.id != peer }
    }

    // Older protected snapshots identified acknowledgements by the exact
    // consent ID. A fresh recovery link can also have an independent grant.
    func isFriendAcknowledgement(_ item: FriendDelivery) -> Bool {
        item.isAcknowledgement ?? (contacts[item.peer.id]?.linkConsent == item.requestID)
    }

    /// An acknowledgement, or an acceptance. From either on, this phone may write to them, so what it
    /// writes has to reach the relay later.
    func opensChat(_ item: FriendDelivery) -> Bool {
        isFriendAcknowledgement(item) || friendWaits?[item.requestID]?.acceptanceID == item.deliveryID
    }

    private func pendingOpening(for pin: Contact) -> FriendDelivery? {
        friendOutbox.values.first {
            $0.peer == pin.card && $0.peerGeneration == pin.suspensionGeneration && opensChat($0)
        }
    }

    func awaitsFriendConfirmation(_ peer: UUID) -> Bool {
        guard let pin = contacts[peer] else { return false }
        return pendingOpening(for: pin) != nil
    }

    mutating func finishFriendDelivery(_ item: FriendDelivery, uploaded: Bool, now: Int64) {
        guard friendOutbox[item.deliveryID] == item else { return }
        let opens = opensChat(item)
        friendOutbox[item.deliveryID] = nil
        guard opens, let pin = contacts[item.peer.id], pin.card == item.peer,
              !pin.changed, pin.suspensionGeneration == item.peerGeneration else { return }
        if !uploaded { retire(item.requestID, of: pin, now: now) }
        // An acceptance still waits for their acknowledgement.
        else if isFriendAcknowledgement(item) { connect(pin, request: item.requestID) }
    }

    /// Retire only the provisional access from this exact acceptance.
    /// A crossed link, earlier receipt or separate comparison can stand.
    private mutating func retire(_ consent: UUID, of pin: Contact, now: Int64) {
        let peer = pin.card.id
        guard pin.linkConsent == consent else { return }
        let next = pendingOpening(for: pin)
        contacts[peer]?.linkConsent = next?.requestID
        guard contacts[peer]?.canSend != true else { return }
        contacts[peer]?.unconfirmed = true
        for message in pin.outbox where !message.isConfirmation {
            finish(message, peer: peer, status: .failed)
        }
        for send in groupOutbox.values where send.progress.recipients[peer] == .queued
            && !canMessage(peer, in: .group(send.batch.groupID)) {
            finishGroupSend(send.batch.messageID, peer: nil, status: .failed, review: true)
        }
        for (id, send) in videoOutbox where send.progress.recipients[peer] == .queued {
            if send.isStory {
                trimStory(id)
                continue
            }
            // A submitted group commit predates this pending receipt. Its
            // exact retry still checks the original cards and generations.
            if let batch = send.batch, send.submitted || canMessage(peer, in: .group(batch.groupID)) { continue }
            failVideo(id, now: now, review: true)
        }
    }

    mutating func pruneFriendControls(now: Int64) {
        // Keep only the transcript needed to finish a decision issued before
        // expiration. No expired Add remains actionable or queued for upload.
        for (_, request) in pendingFriendRequests ?? [:]
            where request.inviteID == nil && request.expiresAt <= now && request.requester == account?.card {
            if request.decisionDeadline > now { wait(for: request, acceptance: nil, until: request.decisionDeadline) }
        }
        for (id, wait) in friendWaits ?? [:] {
            let pin = contacts[wait.peer.id].flatMap {
                $0.card == wait.peer && !$0.changed && $0.suspensionGeneration == wait.peerGeneration ? $0 : nil
            }
            if wait.expiresAt <= now {
                friendWaits?[id] = nil
                if let pin, wait.acceptanceID != nil { lapse(wait, of: pin, now: now) }
            } else if let pin, wait.acceptanceID != nil, pin.linkConsent == nil {
                // Approved in an earlier build, which held the chat back until now.
                connect(pin, request: wait.binding.id)
            }
        }
        for item in friendOutbox.values where !canUploadFriend(item, now: now) {
            finishFriendDelivery(item, uploaded: false, now: now)
        }
    }
}

private extension LocalState {
    /// Their phone didn't confirm the approval in time. It may never have arrived, and then nothing that
    /// was sent behind it could be opened.
    mutating func lapse(_ wait: FriendWait, of pin: Contact, now: Int64) {
        let peer = pin.card.id, consent = wait.binding.id, approved = wait.expiresAt - FriendLink.lifetime
        retire(consent, of: pin, now: now)
        guard pin.linkConsent == consent, contacts[peer]?.canSend == false else { return }
        // What went out in an earlier friendship did arrive, or failed for reasons of its own.
        for item in history.values where item.conversation == .direct(peer) && item.outgoing && !item.isNotice
            && item.issuedAt >= approved && item.readers.isEmpty && item.receivers.isEmpty {
            history[item.id]?.status = .failed
        }
    }
}

extension LocalState {
    /// Try a control without consuming a prekey or advancing the chat ratchet
    /// on failure. A non-control packet may still belong to the chat path.
    mutating func receiveFriendControl(_ packet: Packet, from peer: UUID, delivery: UUID,
                                      expiry: Int64, now: Int64) throws -> Bool {
        let me = try enrolled().card
        let receipt = Receipt.delivery(sender: peer, id: delivery)
        guard expiry > now, peer != me.id, (1...65_536).contains(packet.bytes.count) else { return false }
        if let end = receipts[receipt], end > now { return true }
        guard expectsFriendControl(from: peer, now: now) || hasOpenFriendInvite(now: now) else { return false }

        let pin: Contact
        if let known = contacts[peer] {
            guard known.card.id == peer, !known.changed else { return false }
            pin = known
        } else {
            guard !records.hasSession(with: peer),
                  let key = try? SignalEngine.presentedKey(packet), SignalEngine.isValidIdentityKey(key)
            else { return false }
            pin = Contact(card: Card(id: peer, identityKey: key))
        }
        let engine = SignalEngine(id: me.id, records: records, pins: [peer: pin.card.identityKey])
        guard let bytes = try? engine.open(packet, from: peer), let control = FriendControl.decode(bytes),
              control.valid(from: pin.card, to: me, delivery: delivery, relayExpiry: expiry, now: now)
        else { return false }

        let binding = control.binding
        switch control.action {
        case let .request(challenge, name, named):
            guard FriendLink.isValidName(name), challenge.count == 32, Data(SHA256.hash(data: challenge)) == binding.challengeDigest,
                  let invite = friendInvites?.values.first(where: binding.matches),
                  pendingFriendRequests?.values.contains(where: { $0.inviteID == invite.id }) != true,
                  receipts[.friendRequest(id: binding.id)] == nil,
                  pendingFriendRequests?[binding.id] == nil, friendWaits?[binding.id] == nil
            else { return false }
            let request = PendingFriendRequest(id: binding.id, inviteID: invite.id, issuer: me, requester: pin.card,
                                               peerGeneration: pin.suspensionGeneration, challengeDigest: invite.challengeDigest,
                                               issuedAt: invite.issuedAt, expiresAt: invite.expiresAt, name: name, named: named)
            records = try engine.records()
            store(request, pin: pin)
            // If nothing can be sealed for them yet, `answerKnownOffers` does this after a later claim.
            if hasOffered(to: pin.card) { try? decideFriendRequest(invite.id, approve: true, now: now) }

        case .accept, .decline:
            if let request = pendingFriendRequests?[binding.id] {
                guard request.inviteID == nil, FriendBinding(request) == binding,
                      request.peerGeneration == pin.suspensionGeneration else { return false }
            } else {
                guard let wait = friendWaits?[binding.id], wait.binding == binding, wait.acceptanceID == nil,
                      wait.peerGeneration == pin.suspensionGeneration, wait.expiresAt > now else { return false }
            }
            let sent = friendOutbox.values.first { $0.requestID == binding.id && $0.peer == pin.card }
            if case .accept(let name) = control.action {
                let ack = FriendControl(binding: binding, deliveryID: UUID(), expiresAt: control.expiresAt,
                                        action: .acknowledgement(acceptanceID: delivery))
                try queueFriendControl(ack, to: pin, now: now, using: engine)
                // A fresh request may be repairing a missed receipt. Preserve
                // an older grant until this one has reached the relay.
                if pin.linkConsent == nil { connect(pin, request: binding.id) }
                adopt(name, from: peer, now: now)
            } else {
                records = try engine.records()
            }
            pendingFriendRequests?[binding.id] = nil
            friendWaits?[binding.id] = nil
            if let sent { friendOutbox[sent.deliveryID] = nil }

        case let .acknowledgement(acceptanceID):
            guard let wait = friendWaits?[binding.id], wait.binding == binding, wait.acceptanceID == acceptanceID,
                  wait.peerGeneration == pin.suspensionGeneration, wait.expiresAt == control.expiresAt
            else { return false }
            records = try engine.records()
            connect(pin, request: binding.id)
            friendWaits?[binding.id] = nil
            friendOutbox[acceptanceID] = nil
        }
        receipts[receipt] = control.expiresAt
        return true
    }

    private mutating func connect(_ pin: Contact, request: UUID) {
        befriend(pin.card.id)
        contacts[pin.card.id]?.linkConsent = request
        contacts[pin.card.id]?.unconfirmed = nil
    }
}
