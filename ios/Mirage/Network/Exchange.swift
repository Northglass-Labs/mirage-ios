import Foundation
import SignalKit

struct Envelope: Codable, Sendable {
    let deliveryID: String
    let recipient: String
    let expiresAt: Int64
    let kind: UInt8
    let packet: Data
    let attachmentID: String?
    let ciphertext: Data?
    let sender: String?
    var group: GroupReceipt?
    var videoManifest: VideoManifest?
    /// Asks the relay to notify the recipient. A photo or video does that by itself.
    var alert: Bool?
}

private struct Entry: Decodable, Sendable {
    let deliveryID: UUID
    let sender: UUID
    let expiresAt: Int64
    let hasAttachment: Bool?
}

private struct Page: Decodable {
    struct Row: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
    }
    let entries: [Row]
    let cursor: Int?
}

struct SyncTime: Sendable {
    let now: Date
    private let start = ContinuousClock.now
    init(_ now: Date) { self.now = now }

    var milliseconds: Int64 {
        let elapsed = start.duration(to: .now).components
        return Int64(now.timeIntervalSince1970 * 1000) + elapsed.seconds * 1000
            + elapsed.attoseconds / 1_000_000_000_000_000
    }
}

actor Exchange {
    enum Failure: Error { case policyChanged }

    let vault: Vault
    let relay: Relay
    private var syncing = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(vault: Vault, relay: Relay) {
        self.vault = vault
        self.relay = relay
    }

    /// One sync, or one part of a story, at a time.
    func enter() async {
        if syncing { await withCheckedContinuation { waiting.append($0) } }
        syncing = true
    }

    func leave() {
        if waiting.isEmpty { syncing = false } else { waiting.removeFirst().resume() }
    }

    func sendText(_ body: String, to peer: UUID, reply: ItemReference? = nil, story: Bool = false,
                  expectedPolicy: ChatPolicy) async throws -> UUID {
        try await sendChat(to: peer, reply: reply, story: story) { policy, _ in
            guard policy == expectedPolicy else { throw Failure.policyChanged }
            return .text(body: body, policy: policy)
        }
    }

    func setDuration(_ duration: ChatDuration, for peer: UUID) async throws -> UUID {
        try await sendChat(to: peer) { policy, sender in
            guard policy.revision < UInt64.max - 1 else { throw ChatPacket.Failure.invalidPolicy }
            return .setting(policy: ChatPolicy(duration: duration, revision: policy.revision + 1, author: sender))
        }
    }

    private func sendChat(to peer: UUID, reply: ItemReference? = nil, story: Bool = false,
                          payload: @Sendable (ChatPolicy, UUID) throws -> ChatPacket.Payload) async throws -> UUID {
        try await vault.transaction { state in
            let me = try state.enrolled().card
            guard let contact = state.contacts[peer], contact.canSend else { throw Pairing.Failure.notReady }
            let engine = SignalEngine(id: me.id, records: state.records, pins: [peer: contact.card.identityKey])
            return try state.queueChat(payload(contact.policy, me.id), to: peer, reply: reply, story: story, using: engine)
        }
    }

    func send(_ photo: SealedPhoto, to peer: UUID, seconds: Int?, retention: Retention,
              expectedPolicy: ChatPolicy? = nil, access: ViewingAccess? = nil) async throws -> UUID {
        let issuedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try PhotoCodec.verifyDigest(photo.ciphertext, expected: photo.digest)
        let id = UUID(), delivery = UUID()
        return try await vault.transaction(staging: photo.ciphertext, id: id) { state in
            guard access?.isValid != false else { throw Pairing.Failure.notReady }
            let me = try state.enrolled().card
            guard let contact = state.contacts[peer], contact.canSend else { throw Pairing.Failure.notReady }
            if retention == .saved, expectedPolicy != contact.policy { throw Failure.policyChanged }
            let snap = try Snap(senderID: me.id, recipientID: peer, issuedAt: issuedAt, digest: photo.digest,
                                key: photo.key, seconds: seconds, retention: retention,
                                messageID: delivery, attachmentID: id,
                                policy: retention == .saved ? contact.policy : nil, openToken: UUID())
            let engine = SignalEngine(id: me.id, records: state.records, pins: [peer: contact.card.identityKey])
            let packet = try engine.seal(JSONEncoder().encode(snap), to: peer)
            state.records = try engine.records()
            state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: true)
            state.contacts[peer]?.outbox.append(Outgoing(deliveryID: delivery, expiresAt: snap.expiresAt,
                                                        packet: packet, attachmentID: id))
            state.statuses[delivery] = SendRecord(recipient: peer, issuedAt: issuedAt, status: .queued,
                                                   assetID: retention == .saved ? id : nil)
            return delivery
        }
    }

    /// Throws the first failure, even if video could go on.
    @discardableResult
    func sync(now: Date) async throws -> Bool {
        let result = try await syncAll(now: now)
        if let failure = result.failure { throw failure }
        return result.moreVideo
    }

    struct SyncResult: Sendable {
        /// The first error from the steps before video. It didn't stop the others.
        let failure: Error?
        /// More video work is ready now.
        let moreVideo: Bool
    }

    /// Throws only if the sync couldn't go on, or if video itself has to wait.
    func syncAll(now: Date) async throws -> SyncResult {
        let clock = SyncTime(now)
        await enter()
        defer { leave() }
        try Task.checkCancellation()
        let (account, queue) = try await vault.transaction { state in
            state.pruneFriendLinks(now: clock.milliseconds)
            state.pruneOpens(now: clock.milliseconds)
            state.pruneEvents(now: clock.milliseconds)
            state.pruneMarks(now: clock.milliseconds)
            state.receipts = state.receipts.filter { $0.value > clock.milliseconds }
            _ = state.sweepVideoTransfers(at: clock.milliseconds)
            return (try state.enrolled(), state.contacts.flatMap { peer, contact in
                let waiting = state.awaitsFriendConfirmation(peer)
                return contact.outbox.map { (peer, $0, waiting) }
            })
        }
        let client = relay.authenticated(account)
        var failure: Error?
        // People who still wait for something from an earlier attempt. What this phone sends by itself
        // waits as well.
        var stuck = Set<UUID>()
        for (peer, item, waiting) in queue where !waiting {
            try Task.checkCancellation()
            do { try await upload(item, to: peer, overtaking: stuck.contains(peer), client: client, clock: clock) }
            catch {
                stuck.insert(peer)
                failure = failure ?? error
            }
        }
        do { try await Pairing(vault: vault, relay: relay).replenish() }
        catch { failure = failure ?? error }

        await syncMutes(client: client)

        let groups = GroupService(vault: vault, relay: relay)
        var refreshed = Set<UUID>()
        do {
            let result = try await groups.refreshGroups()
            refreshed = result.ready
            failure = failure ?? result.failure
            try await groups.connectMembers(account: account, ready: refreshed)
            try await groups.uploadConfirmations(account: account, clock: clock, ready: refreshed)
        } catch { failure = failure ?? error }
        do { try await uploadGroups(account: account, clock: clock, ready: refreshed) }
        catch { failure = failure ?? error }

        // Trust may have changed since a video began to move. Build 6 also left downloaded packets
        // sealed until the last part, so open them before newer messages age them further.
        if try await vault.inspect({ state, _ in !state.videoInbox.isEmpty || !state.videoOutbox.isEmpty }) {
            let ready = refreshed
            do {
                _ = try await vault.transaction { state in
                    state.pruneUploads(now: clock.milliseconds, ready: ready)
                    return try state.prepareDownloads(account: account, now: clock.milliseconds, ready: ready)
                }
            } catch { failure = failure ?? error }
        }

        var cursor: Int?
        var deferred: [Entry] = []
        var candidates: [Entry] = []
        // Senders whose deliveries couldn't all be taken. One may be the item of a held reaction.
        var arriving = Set<UUID>()
        var listed = false, unreadable = false
        // Up to 250 waiting deliveries, 25 entries per page. Unopened stories are up to 100 of them.
        for _ in 0..<10 {
            let page: Page
            do { page = try await client.post(.list, cursor.map { ["cursor": $0] } ?? [:], as: Page.self) }
            catch { failure = failure ?? error; break }
            for row in page.entries {
                try Task.checkCancellation()
                guard let entry = row.entry else {
                    failure = failure ?? Relay.Failure.invalidResponse
                    unreadable = true
                    continue
                }
                do {
                    switch try await receive(entry, account: account, client: client, clock: clock, groupsReady: refreshed) {
                    case .deferContent: deferred.append(entry)
                    case .candidate: candidates.append(entry)
                    case .skip: arriving.insert(entry.sender)
                    default: break
                    }
                } catch {
                    arriving.insert(entry.sender)
                    failure = failure ?? error
                }
            }
            guard let next = page.cursor, next > (cursor ?? 0) else {
                listed = !unreadable
                break
            }
            cursor = next
        }
        if try await vault.inspect({ state, _ in
            state.groups.values.contains { $0.active && $0.pendingPolicy != nil }
                || state.groupOutbox.values.contains { $0.timer != nil }
        }) {
            do {
                let result = try await groups.refreshGroups()
                refreshed = result.ready
                failure = failure ?? result.failure
                try await vault.transaction { state in
                    guard try state.enrolled().card == account.card else { throw Pairing.Failure.identityChanged }
                    state.reconcileGroupTimers(ready: result.ready, now: clock.milliseconds)
                }
            } catch {
                refreshed = []
                failure = failure ?? error
            }
        }
        // A later confirmation can unlock user content from an earlier page.
        for entry in deferred {
            try Task.checkCancellation()
            do {
                if try await receive(entry, account: account, client: client, clock: clock,
                                     groupsReady: refreshed) != .acknowledge { arriving.insert(entry.sender) }
            } catch {
                arriving.insert(entry.sender)
                failure = failure ?? error
            }
        }
        try Task.checkCancellation()
        if try await vault.inspect({ state, _ in
            state.heldEvents?.isEmpty == false || state.heldMarks?.isEmpty == false || state.holdsOpens
        }) {
            let (ready, unread) = (refreshed, listed ? arriving : nil)
            do {
                try await vault.transaction { state in
                    try state.requireCurrentAccount(account)
                    state.settleEvents(now: clock.milliseconds, ready: ready, arriving: unread)
                    state.settleOpens(now: clock.milliseconds, ready: ready)
                    state.settleMarks(now: clock.milliseconds, ready: ready, arriving: unread)
                }
            } catch { failure = failure ?? error }
        }
        do { try await syncFriendControls(account: account, clock: clock) }
        catch { failure = failure ?? error }
        do { try await syncOpens(account: account, clock: clock, ready: refreshed, except: stuck) }
        catch { failure = failure ?? error }
        do { try await syncEvents(account: account, clock: clock, ready: refreshed, except: stuck) }
        catch { failure = failure ?? error }
        // The issuer may have just one free inbox slot. Its confirmation
        // must reach the relay before any chat that depends on it.
        for (peer, item, waiting) in queue where waiting {
            try Task.checkCancellation()
            do { try await upload(item, to: peer, overtaking: stuck.contains(peer), client: client, clock: clock) }
            catch {
                stuck.insert(peer)
                failure = failure ?? error
            }
        }
        for entry in try await friendCandidates(candidates, account: account, clock: clock) {
            try Task.checkCancellation()
            do {
                _ = try await receive(entry, account: account, client: client, clock: clock,
                                      groupsReady: refreshed, inspectCandidate: true)
            } catch { failure = failure ?? error }
        }
        // A relay without the optional video routes must still carry chat.
        try Task.checkCancellation()
        try? await syncCapabilities(account: account)
        // Receipts go last, once it's known who can read them.
        try Task.checkCancellation()
        stuck = try await syncMarks(account: account, clock: clock, ready: refreshed, except: stuck)
        let transfer = VideoTransfer(vault: vault, relay: relay, ready: refreshed)
        let more = try await transfer.step(clock: clock)
        // A video may have just arrived.
        try await syncMarks(account: account, clock: clock, ready: refreshed, except: stuck)
        return SyncResult(failure: failure, moreVideo: more)
    }

    private func upload(_ item: Outgoing, to peer: UUID, overtaking: Bool, client: Relay, clock: SyncTime) async throws {
        if overtaking {
            let passed = try await vault.inspect { state, _ in state.contacts[peer]?.overtaken ?? 0 }
            guard passed < Contact.overtakingLimit else { return }
        }
        guard let request = try await vault.prepare(item, peer: peer, clock: clock) else { return }
        let status: SendStatus
        do {
            _ = try await client.post(.send, request, as: Empty.self)
            status = .sent
        } catch Relay.Failure.status(let code) where [400, 409, 413].contains(code) {
            status = .failed
        }
        try await vault.transaction { state in
            guard state.contacts[peer]?.outbox.contains(item) == true else { return }
            state.finish(item, peer: peer, status: status)
            state.contacts[peer]?.countSent(overtaking: overtaking)
        }
    }

    // Reserve the next slice in the protected vault. Track a delivery ID
    // because successful acknowledgements shrink pages.
    private func friendCandidates(_ entries: [Entry], account: Account, clock: SyncTime) async throws -> [Entry] {
        guard !entries.isEmpty else { return [] }
        return try await vault.transaction { state in
            guard state.isCurrentAccount(account), state.hasOpenFriendInvite(now: clock.milliseconds) else { return [] }
            let start = entries.firstIndex { $0.deliveryID == state.friendScanCursor } ?? 0
            let count = min(8, entries.count)
            state.friendScanCursor = entries[(start + count) % entries.count].deliveryID
            return (0..<count).map { entries[(start + $0) % entries.count] }
        }
    }

    /// `waiting` is known here and stays on the relay until someone wants it.
    enum Action { case skip, waiting, fetch, acknowledge, deferContent, candidate }

    /// Signal can't open a packet that waited through a long conversation. Report it once and leave
    /// it until it expires. Trying again can't help, and would show Mirage as offline for the next day.
    private func receive(_ entry: Entry, account: Account, client: Relay, clock: SyncTime,
                         groupsReady: Set<UUID>, inspectCandidate: Bool = false) async throws -> Action {
        do {
            return try await accept(entry, account: account, client: client, clock: clock,
                                    groupsReady: groupsReady, inspectCandidate: inspectCandidate)
        } catch let error as UnreadablePacket {
            let receipt = Receipt.delivery(sender: entry.sender, id: entry.deliveryID)
            try await vault.transaction { state in
                // A video's own rejection may allow a corrected envelope. One that is still downloading
                // is fine, and the error came from an older one.
                guard state.isCurrentAccount(account), state.videoRejections[receipt] == nil,
                      !state.videoInbox.values.contains(where: { $0.receipt == receipt }) else { return }
                var rejection = RejectedVideo(deadline: entry.expiresAt)
                rejection.retry.after = rejection.deadline
                state.videoRejections[receipt] = rejection
            }
            throw error
        }
    }

    private func accept(_ entry: Entry, account: Account, client: Relay, clock: SyncTime,
                        groupsReady: Set<UUID>, inspectCandidate: Bool) async throws -> Action {
        guard entry.expiresAt > clock.milliseconds else { return .skip }
        let peer = entry.sender
        let receipt = Receipt.delivery(sender: peer, id: entry.deliveryID)
        let request = ["deliveryID": entry.deliveryID.uuidString.lowercased()]
        let (plan, pin, removed) = try await vault.inspect { state, _ in
            guard state.isCurrentAccount(account) else { throw Pairing.Failure.identityChanged }
            return (state.inboxAction(entry, ready: groupsReady, now: clock.milliseconds), state.contacts[peer],
                    state.removedFriends?.contains(peer) == true)
        }
        var action = plan
        if inspectCandidate {
            guard plan == .candidate else { return .skip }
            action = .fetch
        }
        if action == .fetch {
            // A listed grant can close before fetch. Leave it unacknowledged
            // and keep progressing other transfers in this sync.
            let envelope: Envelope
            do { envelope = try await client.post(.fetch, request, as: Envelope.self) }
            catch Relay.Failure.status(404) { return .skip }
            guard !inspectCandidate || (envelope.group == nil && envelope.attachmentID == nil
                                        && envelope.ciphertext == nil && envelope.videoManifest == nil)
            else { return .skip }
            guard envelope.deliveryID == request["deliveryID"], envelope.sender == peer.uuidString.lowercased(),
                  envelope.recipient == account.card.id.uuidString.lowercased(),
                  envelope.expiresAt == entry.expiresAt, (2...3).contains(envelope.kind),
                  (1...65_536).contains(envelope.packet.count) else {
                throw Relay.Failure.invalidResponse
            }
            let direct = envelope.group == nil, media = envelope.attachmentID != nil
            let settled = !removed ? nil : try await vault.transaction { state -> Action? in
                let now = clock.milliseconds
                guard state.isCurrentAccount(account), state.discardsDirect(from: peer, now: now) else { return nil }
                if direct { return media ? .acknowledge : nil }
                guard !state.hasGroupPeer(peer, in: groupsReady, now: now) else { return nil }
                // A group this phone can't place yet. Don't download it again on every sync.
                var rejection = state.videoRejections[receipt] ?? RejectedVideo(deadline: entry.expiresAt)
                rejection.retry.wait(now: now, minimum: 60_000)
                state.videoRejections[receipt] = rejection
                return .skip
            }
            if let settled {
                if settled == .acknowledge { _ = try await client.post(.ack, request, as: Empty.self) }
                return settled
            }
            if let manifest = envelope.videoManifest {
                guard envelope.attachmentID == manifest.attachmentID.relayID, envelope.ciphertext == nil
                else { throw Relay.Failure.invalidResponse }
                let (result, invalid) = try await vault.transaction { state -> (Action, Error?) in
                    guard state.canFinishFetch(account, peer: peer, pin: pin) else { return (.skip, nil) }
                    let now = clock.milliseconds
                    guard try !state.queueDownload(envelope, from: peer, deliveryID: entry.deliveryID,
                                                   owner: account.card, manifest: manifest,
                                                   now: now, ready: groupsReady) else { return (.deferContent, nil) }
                    return (.skip, try state.prepareDownloads(account: account, now: now, ready: groupsReady))
                }
                // Thrown only now, so the rejection is saved.
                if let invalid { throw invalid }
                return result
            }
            guard (envelope.attachmentID == nil) == (envelope.ciphertext == nil)
            else { throw Relay.Failure.invalidResponse }
            let packet = Packet(kind: envelope.kind, bytes: envelope.packet)
            if let bytes = envelope.ciphertext, !(29...PhotoCodec.maximumCiphertextBytes).contains(bytes.count) {
                throw PhotoCodec.Failure.invalidSize
            }
            if let group = envelope.group {
                let asset = UUID()
                action = try await vault.transaction(staging: envelope.ciphertext, id: asset) { state in
                    guard state.canFinishFetch(account, peer: peer, pin: pin) else { return .skip }
                    return try state.receiveGroup(envelope, receipt: group, localID: asset,
                                                  now: clock.milliseconds, ready: groupsReady)
                }
            } else if let bytes = envelope.ciphertext {
                let asset = UUID()
                action = try await vault.transaction(staging: bytes, id: asset) { state in
                    let now = clock.milliseconds
                    guard entry.expiresAt > now, state.canFinishFetch(account, peer: peer, pin: pin),
                          let contact = state.contacts[peer],
                          try state.checkIdentity(packet, from: peer) else { return .skip }
                    guard contact.canSend else { return .deferContent }
                    let engine = SignalEngine(id: account.card.id, records: state.records,
                                              pins: [peer: contact.card.identityKey])
                    let snap = try JSONDecoder().decode(Snap.self, from: engine.open(packet, from: peer))
                    guard snap.groupID == nil, snap.senderID == peer, snap.recipientID == account.card.id,
                          snap.messageID == entry.deliveryID,
                          snap.attachmentID.uuidString.lowercased() == envelope.attachmentID,
                          ChatPacket.validWindow(issuedAt: snap.issuedAt, expiresAt: snap.expiresAt,
                                                 relayExpiry: entry.expiresAt, now: now) else {
                        throw Snap.Failure.invalidDescriptor
                    }
                    try PhotoCodec.verifyDigest(bytes, expected: snap.digest)
                    let message = Receipt.message(sender: peer, id: snap.messageID)
                    if state.receipts[message] == nil {
                        state.recordPhoto(StoredPhoto(snap: snap, assetID: asset), outgoing: false)
                        state.noteDelivered(asset, now: now)
                        state.receipts[message] = snap.expiresAt
                    }
                    state.records = try engine.records()
                    state.receipts[receipt] = snap.expiresAt
                    return .acknowledge
                }
            } else {
                action = try await vault.transaction { state in
                    let now = clock.milliseconds
                    guard entry.expiresAt > now, state.canFinishFetch(account, peer: peer, pin: pin) else { return .skip }
                    if pin != nil, try !state.checkIdentity(packet, from: peer) { return .skip }
                    if entry.hasAttachment != true,
                       try state.receiveFriendControl(packet, from: peer, delivery: entry.deliveryID,
                                                      expiry: entry.expiresAt, now: now) {
                        return .acknowledge
                    }
                    guard let contact = state.contacts[peer], contact.canConfirm || contact.canSend ||
                            state.hasGroupPeer(peer, in: groupsReady, now: now) else {
                        if state.discardsDirect(from: peer, now: now), !state.sharesGroup(with: peer, now: now) {
                            return .acknowledge
                        }
                        return state.expectsFriendControl(from: peer, now: now) ? .deferContent : .skip
                    }
                    return try state.receiveChat(packet, from: peer, deliveryID: entry.deliveryID,
                                                 relayExpiry: entry.expiresAt, now: now, readyGroups: groupsReady)
                        ? .acknowledge : (contact.canSend ? .skip : .deferContent)
                }
            }
        }
        if action == .acknowledge { _ = try await client.post(.ack, request, as: Empty.self) }
        return action
    }
}

private extension LocalState {
    func canFinishFetch(_ account: Account, peer: UUID, pin: Contact?) -> Bool {
        let current = contacts[peer]
        return isCurrentAccount(account) && current?.card == pin?.card && current?.changed != true
            && current?.suspensionGeneration == pin?.suspensionGeneration
    }

    func inboxAction(_ entry: Entry, ready: Set<UUID>, now: Int64) -> Exchange.Action {
        let peer = entry.sender
        guard entry.expiresAt > now, peer != account?.card.id else { return .skip }
        let receipt = Receipt.delivery(sender: peer, id: entry.deliveryID)
        if let end = receipts[receipt], end > now { return .acknowledge }
        if let rejection = videoRejections[receipt], rejection.retry.after > now { return .skip }
        if let known = videoInbox.values.first(where: { $0.receipt == receipt }) { return known.story == true ? .waiting : .skip }
        guard let contact = contacts[peer] else {
            return unknownAction(entry, now: now)
        }
        guard !contact.changed else { return .skip }
        if contact.canSend || contact.canConfirm || hasGroupPeer(peer, in: ready, now: now) { return .fetch }
        if expectsFriendControl(from: peer, now: now) {
            return entry.hasAttachment == true ? .deferContent : .fetch
        }
        if reviewingFriendRequest(from: peer, now: now) {
            return entry.hasAttachment == true ? .skip : .fetch
        }
        // A retained pin protects identity without granting unlimited fetches.
        return unknownAction(entry, now: now)
    }

    private func unknownAction(_ entry: Entry, now: Int64) -> Exchange.Action {
        if entry.hasAttachment == false && hasOpenFriendInvite(now: now) { return .candidate }
        // Only its envelope says whether it was sent to a group.
        return discardsDirect(from: entry.sender, now: now) ? .fetch : .skip
    }
}

private extension Vault {
    // Recheck the live queue and read its asset without yielding to another transaction.
    func prepare(_ item: Outgoing, peer: UUID, clock: SyncTime) throws -> Envelope? {
        let (ready, alert) = try transaction { state -> (Bool, Bool) in
            guard let contact = state.contacts[peer], contact.outbox.contains(item) else { return (false, false) }
            guard item.expiresAt > clock.milliseconds else {
                state.finish(item, peer: peer, status: .failed)
                return (false, false)
            }
            guard !state.awaitsFriendConfirmation(peer) else { return (false, false) }
            if item.isConfirmation { return (item.attachmentID == nil && contact.canConfirm, false) }
            // A new timer shows in the chat, but nobody needs to look at once.
            return (contact.canSend, state.history[item.attachmentID ?? item.deliveryID]?.content != .setting)
        }
        guard ready else { return nil }
        var bytes: Data?
        if let id = item.attachmentID { bytes = try read(id) }
        return Envelope(deliveryID: item.deliveryID.uuidString.lowercased(),
                        recipient: peer.uuidString.lowercased(), expiresAt: item.expiresAt,
                        kind: item.packet.kind, packet: item.packet.bytes,
                        attachmentID: item.attachmentID?.uuidString.lowercased(), ciphertext: bytes, sender: nil,
                        alert: alert ? true : nil)
    }
}
