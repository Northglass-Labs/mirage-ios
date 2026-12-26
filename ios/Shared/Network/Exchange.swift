import Foundation
import SignalKit
import Synchronization

struct Envelope: Codable, Equatable, Sendable {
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
    /// Goes with an alert for a reaction: whether it is to a "snap" or to something in the "chat".
    var reaction: String?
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

    /// A delivery as the relay lists it.
    struct Entry: Decodable, Sendable {
        let deliveryID: UUID
        let sender: UUID
        let expiresAt: Int64
        let hasAttachment: Bool?
    }

    struct Page: Decodable {
        struct Row: Decodable {
            let entry: Entry?
            init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
        }
        let entries: [Row]
        let cursor: Int?
    }

    /// Set by whoever waits for what arrives, for one sync. Called once the inbox is taken, as the rest of a sync can
    /// take minutes. While it moves videos, it calls this between them. Then it also knows whether anything else has
    /// failed. What was stored, the vault says itself.
    @TaskLocal static var taken: (@Sendable (_ failed: Bool?) -> Void)?
    /// Set by whoever knows when to read what the relay has, for one sync. What waits on this phone for a friend's chat was
    /// sent before. What waits for a group, reactions and videos go after it.
    @TaskLocal static var reading: (@Sendable () async -> Void)?

    let vault: Vault
    let relay: Relay
    private var syncing = false
    private(set) var waiting: [CheckedContinuation<Void, Never>] = []
    /// How long a sync goes on with videos and stories before the next one looks into the inbox again.
    /// As long, a story that someone watches keeps a sync waiting.
    let videoTime: Duration
    private let hurried = Mutex(false)

    /// A question to the relay whose answer hardly changes by itself.
    struct Asked {
        private let account: UUID, people: Set<UUID>, at: Int64, published: Int

        init(_ account: Account, about people: Set<UUID> = [], at: Int64, published: Int) {
            self.account = account.card.id
            self.people = people
            self.at = at
            self.published = published
        }

        /// After five minutes, about someone new, or if this phone has published keys meanwhile. What it sends
        /// uses up none of them, and in a busy chat every sync sends something.
        func isDue(since last: Asked?) -> Bool {
            guard let last, last.account == account, last.published == published else { return true }
            // This phone's clock may have gone back since.
            return !(0..<300_000).contains(at - last.at) || !people.isSubset(of: last.people)
        }
    }
    let tally = Relay.Tally()
    private var keysAsked: Asked?
    private let claimPauses = ClaimPauses()
    var capabilitiesAsked: Asked?

    init(vault: Vault, relay: Relay, videoTime: Duration = .seconds(20)) {
        self.vault = vault
        self.videoTime = videoTime
        var relay = relay
        relay.tally = tally
        self.relay = relay
    }

    /// Something is new. A sync that moves videos ends after the current part, so that another can begin.
    nonisolated func hurry() { hurried.withLock { $0 = true } }

    private var isWanted: Bool { !waiting.isEmpty || hurried.withLock { $0 } }

    /// One sync, or one story that loads, at a time, in the order in which they asked.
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
            let packet = try engine.seal(JSONEncoder().encode(snap), to: peer, now: issuedAt)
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
        /// When something that the relay refused may be sent again, at the earliest. Nil if nothing waits.
        let resend: Date?
    }

    /// Throws only if the sync couldn't go on, or if video itself has to wait.
    func syncAll(now: Date) async throws -> SyncResult {
        let clock = SyncTime(now)
        await enter()
        defer { leave() }
        hurried.withLock { $0 = false }
        let began = clock.milliseconds
        try Task.checkCancellation()
        let (account, queue, held) = try await vault.transaction { state in
            state.pruneFriendLinks(now: clock.milliseconds)
            state.pruneOpens(now: clock.milliseconds)
            state.pruneEvents(now: clock.milliseconds)
            state.pruneMarks(now: clock.milliseconds)
            state.mutedStrangers = state.mutedStrangers?.filter { $0.value > clock.milliseconds }
            state.receipts = state.receipts.filter { $0.value > clock.milliseconds }
            _ = state.sweepVideoTransfers(at: clock.milliseconds)
            let held = state.contacts.filter { !$1.outbox.isEmpty && $1.waitsToSend(at: clock.milliseconds) }.keys
            return (try state.enrolled(), state.contacts.flatMap { peer, contact in
                let waiting = state.awaitsFriendConfirmation(peer)
                return held.contains(peer) ? [] : contact.outbox.map { (peer, $0, waiting) }
            }, Set(held))
        }
        let client = relay.authenticated(account)
        var failure: Error?
        // People who still wait for something from an earlier attempt. What this phone sends by itself
        // waits as well.
        var stuck = held
        for (peer, item, waiting) in queue where !waiting {
            try Task.checkCancellation()
            do { try await upload(item, to: peer, overtaking: stuck.contains(peer), client: client, clock: clock) }
            catch {
                let problem = try await hold(peer, after: error, stuck: &stuck, clock: clock)
                failure = failure ?? problem
            }
        }
        await syncMutes(client: client)
        // Before the groups too: the relay also says when one of them has changed.
        await Self.reading?()
        try Task.checkCancellation()

        let groups = GroupService(vault: vault, relay: relay)
        var refreshed = Set<UUID>()
        // People in groups that this phone can't place. Nil unless it knows all of its groups.
        var unplaced: Set<UUID>?
        do {
            let result = try await groups.refreshGroups()
            refreshed = result.ready
            if result.failure == nil { unplaced = result.unplaced }
            failure = failure ?? result.failure
        } catch { failure = failure ?? error }
        do {
            let problem = try await groups.connect(account: account, clock: clock, ready: refreshed, pauses: claimPauses)
            failure = failure ?? problem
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
        Self.taken?(nil)
        // Nothing in the inbox waits for new keys.
        do {
            let asking = Asked(account, at: clock.milliseconds, published: tally.value), isDue = asking.isDue(since: keysAsked)
            let problem = try await Pairing(vault: vault, relay: relay).replenish(counting: isDue, clock: clock)
            if isDue { keysAsked = asking }
            failure = failure ?? problem
        } catch { failure = failure ?? error }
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
                let problem = try await hold(peer, after: error, stuck: &stuck, clock: clock)
                failure = failure ?? problem
            }
        }
        var unwanted: [Entry] = []
        let inspected = try await inspected(candidates, unplaced: unplaced, account: account, clock: clock)
        for entry in inspected {
            try Task.checkCancellation()
            do {
                if try await receive(entry, account: account, client: client, clock: clock,
                                     groupsReady: refreshed, inspectCandidate: true) == .unwanted { unwanted.append(entry) }
            } catch { failure = failure ?? error }
        }
        // Someone in a group that this phone can't place may still be wanted.
        unwanted.removeAll { unplaced?.contains($0.sender) != false }
        if !unwanted.isEmpty {
            do { try await throwAway(unwanted, account: account, client: client, clock: clock, groups: groups) }
            catch { failure = failure ?? error }
        }
        // A relay without the optional video routes must still carry chat.
        try Task.checkCancellation()
        try? await syncCapabilities(account: account, clock: clock)
        // Receipts go last, once it's known who can read them.
        try Task.checkCancellation()
        stuck = try await syncMarks(account: account, clock: clock, ready: refreshed, except: stuck)
        let transfer = VideoTransfer(vault: vault, relay: relay, ready: refreshed)
        let end = ContinuousClock.now + videoTime, failed = failure != nil, left = Mutex(stuck)
        let more = try await transfer.step(clock: clock) { [ready = refreshed] in
            guard .now < end, await !self.isWanted else { return false }
            // A video may have just arrived. Neither its sender nor whoever looks at the chat waits for the next.
            // Whoever couldn't be told isn't tried again, as the videos would wait for that each time.
            let tried = try await self.syncMarks(account: account, clock: clock, ready: ready, except: left.withLock { $0 })
            left.withLock { $0 = tried }
            Self.taken?(failed)
            return true
        }
        try await syncMarks(account: account, clock: clock, ready: refreshed, except: left.withLock { $0 })
        // A short wait may have ended during this sync, after its turn.
        let resend = try await vault.inspect { state, _ in state.nextSend(after: began) }
        return SyncResult(failure: failure, moreVideo: more,
                          resend: resend.map { Date(timeIntervalSince1970: Double($0) / 1000) })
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
            if status == .sent, !overtaking { state.contacts[peer]?.retry = nil }
        }
    }

    /// Something couldn't be sent to this person. If the relay refused it, the next sync that tries again is
    /// further away each time. Return what is wrong with the connection. A full inbox isn't.
    private func hold(_ peer: UUID, after error: Error, stuck: inout Set<UUID>, clock: SyncTime) async throws -> Error? {
        let first = stuck.insert(peer).inserted
        guard case Relay.Failure.status(let code) = error, code == 429 || code >= 500 else { return error }
        if first { try await vault.transaction { $0.contacts[peer]?.retry.backOff(now: clock.milliseconds) } }
        return code == 429 ? nil : error
    }

    // Reserve the next slice in the protected vault. Track a delivery ID
    // because successful acknowledgements shrink pages.
    private func inspected(_ entries: [Entry], unplaced: Set<UUID>?, account: Account,
                           clock: SyncTime) async throws -> [Entry] {
        guard !entries.isEmpty else { return [] }
        return try await vault.transaction { state in
            guard state.isCurrentAccount(account) else { return [] }
            // Look for a friend request, or for what can be thrown away.
            let open = state.hasOpenFriendInvite(now: clock.milliseconds)
            let entries = entries.filter {
                (open && $0.hasAttachment == false) || unplaced?.contains($0.sender) == false
            }
            guard !entries.isEmpty else { return [] }
            let start = entries.firstIndex { $0.deliveryID == state.friendScanCursor } ?? 0
            let count = min(8, entries.count)
            state.friendScanCursor = entries[(start + count) % entries.count].deliveryID
            return (0..<count).map { entries[(start + $0) % entries.count] }
        }
    }

    /// Finish with what nobody here asked for. That is final, so look at the groups once more. Someone may
    /// have joined one and written to it since this sync first looked.
    private func throwAway(_ entries: [Entry], account: Account, client: Relay, clock: SyncTime,
                           groups: GroupService) async throws {
        let known = try await groups.refreshGroups()
        if let failure = known.failure { throw failure }
        for entry in entries where !known.unplaced.contains(entry.sender) {
            try Task.checkCancellation()
            let finished = try await vault.transaction { state in
                let now = clock.milliseconds
                guard state.isCurrentAccount(account), state.refusesDirect(from: entry.sender, now: now),
                      !state.sharesGroup(with: entry.sender, now: now),
                      state.inboxAction(entry, ready: known.ready, now: now) == .candidate else { return false }
                state.receipts[.delivery(sender: entry.sender, id: entry.deliveryID)] = entry.expiresAt
                // While a link is out, their next message may be a request.
                if state.contacts[entry.sender] == nil, !state.hasFriendLink { state.muteStranger(entry.sender, now: now) }
                return true
            }
            if finished { _ = try await client.post(.ack, ["deliveryID": entry.deliveryID.relayID], as: Empty.self) }
        }
        await syncMutes(client: client)
    }

    /// `waiting` is known here and stays on the relay until someone wants it, or a push leaves it for the app and needs no
    /// other look at it. `unwanted` came from someone
    /// who has no business with this phone. `forGroup` is only for a push: nothing can be said before the groups are known.
    enum Action { case skip, waiting, fetch, acknowledge, deferContent, candidate, unwanted, forGroup }

    /// Signal can't open a packet that waited through a long conversation. Report it once and leave
    /// it until it expires. Trying again can't help, and would show Mirage as offline for the next day.
    /// One that this phone put off itself isn't reported, as nothing is wrong with the connection.
    /// A push has nobody to report to. It forgets such a packet, and the app meets it on its own.
    /// `groupsReady` is nil only on a push that hasn't asked for the groups.
    func receive(_ entry: Entry, account: Account, client: Relay, clock: SyncTime, groupsReady: Set<UUID>?,
                 inspectCandidate: Bool = false, onPush: Bool = false) async throws -> Action {
        do {
            return try await accept(entry, account: account, client: client, clock: clock, groupsReady: groupsReady,
                                    inspectCandidate: inspectCandidate, onPush: onPush)
        } catch let error as UnreadablePacket where !onPush {
            let receipt = Receipt.delivery(sender: entry.sender, id: entry.deliveryID)
            let waited = try await vault.transaction { state in
                // A video's own rejection may allow a corrected envelope. One that is still downloading
                // is fine, and the error came from an older one.
                guard state.isCurrentAccount(account), state.videoRejections[receipt]?.digest == nil,
                      !state.videoInbox.values.contains(where: { $0.receipt == receipt }) else { return false }
                let waited = state.videoRejections[receipt] != nil
                state.settle(receipt, until: entry.expiresAt)
                return waited
            }
            if waited { return .skip }
            throw error
        }
    }

    private func accept(_ entry: Entry, account: Account, client: Relay, clock: SyncTime,
                        groupsReady known: Set<UUID>?, inspectCandidate: Bool, onPush: Bool) async throws -> Action {
        guard entry.expiresAt > clock.milliseconds else { return .skip }
        let groupsReady = known ?? []
        let peer = entry.sender
        let receipt = Receipt.delivery(sender: peer, id: entry.deliveryID)
        let request = ["deliveryID": entry.deliveryID.uuidString.lowercased()]
        let (plan, pin, removed) = try await vault.inspect { state, _ in
            guard state.isCurrentAccount(account) else { throw Pairing.Failure.identityChanged }
            return (onPush ? state.pushAction(entry, ready: known, now: clock.milliseconds)
                        : state.inboxAction(entry, ready: groupsReady, now: clock.milliseconds), state.contacts[peer],
                    state.removedFriends?.contains(peer) == true)
        }
        var action = plan
        if inspectCandidate {
            guard plan == .candidate else { return .skip }
            // A friend request has no picture, so there's no need to download one.
            guard entry.hasAttachment == false else { return .unwanted }
            action = .fetch
        }
        if action == .fetch {
            // A listed grant can close before fetch. Leave it unacknowledged
            // and keep progressing other transfers in this sync.
            let envelope: Envelope
            do {
                envelope = try await onPush ? client.fetchPacket(of: entry) : client.post(.fetch, request, as: Envelope.self)
            } catch Relay.Failure.status(404) { return .skip }
            guard !inspectCandidate || (envelope.group == nil && envelope.attachmentID == nil
                                        && envelope.ciphertext == nil && envelope.videoManifest == nil) else {
                // It isn't a request, but it isn't clear that nobody will want it.
                try await vault.transaction { state in
                    guard state.isCurrentAccount(account) else { return }
                    state.putOff(receipt, until: entry.expiresAt, now: clock.milliseconds)
                }
                return .skip
            }
            guard envelope.deliveryID == request["deliveryID"], envelope.sender == peer.uuidString.lowercased(),
                  envelope.recipient == account.card.id.uuidString.lowercased(),
                  envelope.expiresAt == entry.expiresAt, (2...3).contains(envelope.kind),
                  (1...65_536).contains(envelope.packet.count) else {
                throw Relay.Failure.invalidResponse
            }
            if onPush, envelope.group != nil {
                // The receipt covers a photo as text, which the extension has no memory for. A video isn't in it.
                if envelope.attachmentID != nil, envelope.videoManifest == nil { return .waiting }
                guard known != nil else { return .forGroup }
            }
            let direct = envelope.group == nil, media = envelope.attachmentID != nil
            let settled = !removed ? nil : try await vault.transaction { state -> Action? in
                let now = clock.milliseconds
                guard state.isCurrentAccount(account), state.discardsDirect(from: peer, now: now) else { return nil }
                if direct { return media ? .acknowledge : nil }
                guard !state.hasGroupPeer(peer, in: groupsReady, now: now) else { return nil }
                // A group this phone can't place yet.
                state.putOff(receipt, until: entry.expiresAt, now: now)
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
                                                   now: now, ready: groupsReady)
                    else {
                        return (envelope.group.map { state.deferGroup($0.groupID, entry, now: now) }
                                    ?? state.deferDirect(entry, now: now), nil)
                    }
                    let invalid = try state.prepareDownloads(account: account, now: now, ready: groupsReady)
                    if onPush, let invalid { throw invalid }
                    return (.skip, invalid)
                }
                // Thrown only now, so the rejection is saved.
                if let invalid { throw invalid }
                return result
            }
            if onPush, media, envelope.ciphertext == nil {
                let action = try await takePicture(envelope, entry, account: account, client: client, clock: clock, pin: pin)
                if action == .acknowledge { _ = try await client.post(.ack, request, as: Empty.self) }
                return action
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
                    let now = clock.milliseconds
                    guard state.canFinishFetch(account, peer: peer, pin: pin) else { return .skip }
                    return try state.opening(receipt, until: entry.expiresAt, now: now) {
                        let action = try $0.receiveGroup(envelope, receipt: group, localID: asset, now: now, ready: groupsReady)
                        return action == .deferContent ? $0.deferGroup(group.groupID, entry, now: now) : action
                    }
                }
            } else if let bytes = envelope.ciphertext {
                let asset = UUID()
                action = try await vault.transaction(staging: bytes, id: asset) { state in
                    try state.takePhoto(envelope, picture: nil, entry, account: account, pin: pin, assetID: asset,
                                        now: clock.milliseconds)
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
                        if inspectCandidate, state.refusesDirect(from: peer, now: now) {
                            guard state.mayStillAccept(packet, from: peer) else { return .unwanted }
                            state.putOff(receipt, until: entry.expiresAt, now: now)
                            return .skip
                        }
                        return state.expectsFriendControl(from: peer, now: now) ? .deferContent : .skip
                    }
                    return try state.opening(receipt, until: entry.expiresAt, now: now) {
                        try $0.receiveChat(packet, from: peer, deliveryID: entry.deliveryID,
                                           relayExpiry: entry.expiresAt, now: now, readyGroups: groupsReady)
                            ? .acknowledge : (contact.canSend ? .skip : .deferContent)
                    }
                }
            }
        }
        if action == .acknowledge { _ = try await client.post(.ack, request, as: Empty.self) }
        return action
    }
}

private extension LocalState {
    /// When the first wait ends of everything that waits to be sent again. Each counts once, as what still
    /// can't go when its wait ends has another reason. Videos are left out. They ask a full inbox again
    /// after seconds, for as long as it's full, and that would be a sync at every chance.
    func nextSend(after moment: Int64) -> Int64? {
        let held = contacts.filter { !$1.outbox.isEmpty && ($1.retry?.after ?? 0) > moment }
        var waits = held.values.compactMap(\.retry?.after)
        waits += friendOutbox.values.compactMap(\.retry?.after)
        waits += groups.values.flatMap(\.pendingConfirmations).compactMap(\.retry?.after)
        waits += groupOutbox.values.flatMap { send in
            send.retryAt.filter { peer, _ in
                peer == send.batch.sender.id ? send.deadline == nil : send.progress.recipients[peer] == .queued
            }.values
        }
        // The rest goes to nobody who is still to get a message.
        waits += (pendingOpens ?? [:]).compactMap { id, open in
            history[id]?.author.flatMap { held[$0] } == nil ? open.retry?.after : nil
        }
        waits += (pendingEvents ?? [:]).values.compactMap { held[$0.peer] == nil ? $0.retry?.after : nil }
        waits += (pendingMarks ?? [:]).values.compactMap { held[$0.peer] == nil ? $0.retry?.after : nil }
        return waits.filter { $0 > moment }.min()
    }
}

private extension Relay {
    /// What a push needs of a delivery. A reply is in memory as a whole, and this is enough for the largest packet and
    /// a video's list of parts. So one with a picture in it, if the relay doesn't say so in its list, is refused.
    func fetchPacket(of entry: Exchange.Entry) async throws -> Envelope {
        struct Request: Encodable { let deliveryID: String, content: Bool? }
        let request = Request(deliveryID: entry.deliveryID.relayID, content: entry.hasAttachment == true ? false : nil)
        return try await post(.fetch, request, as: Envelope.self, limit: 131_072)
    }
}

extension LocalState {
    /// Why this phone can't take a photo from them now, or nil. The caller commits what it notices, such as another key.
    mutating func photoObstacle(_ envelope: Envelope, _ entry: Exchange.Entry, account: Account, pin: Contact?,
                                now: Int64) throws -> Exchange.Action? {
        let packet = Packet(kind: envelope.kind, bytes: envelope.packet)
        guard entry.expiresAt > now, canFinishFetch(account, peer: entry.sender, pin: pin),
              let contact = contacts[entry.sender],
              try checkIdentity(packet, from: entry.sender) else { return .skip }
        return contact.canSend ? nil : deferDirect(entry, now: now)
    }

    /// A photo in a direct chat, once all of it is here.
    mutating func takePhoto(_ envelope: Envelope, picture: PictureDigest?, _ entry: Exchange.Entry, account: Account, pin: Contact?,
                            assetID: UUID, now: Int64) throws -> Exchange.Action {
        if let obstacle = try photoObstacle(envelope, entry, account: account, pin: pin, now: now) { return obstacle }
        guard let card = contacts[entry.sender]?.card else { return .skip }
        return try opening(.delivery(sender: entry.sender, id: entry.deliveryID), until: entry.expiresAt, now: now) {
            try $0.receivePhoto(envelope, picture: picture, from: card, delivery: entry.deliveryID, assetID: assetID, now: now)
            return .acknowledge
        }
    }

    /// `picture` is for one that went straight into its file. Without it, the envelope has the picture.
    mutating func receivePhoto(_ envelope: Envelope, picture: PictureDigest?, from peer: Card, delivery: UUID,
                               assetID: UUID, now: Int64) throws {
        let me = try enrolled().card
        let engine = SignalEngine(id: me.id, records: records, pins: [peer.id: peer.identityKey])
        let bytes = try engine.open(Packet(kind: envelope.kind, bytes: envelope.packet), from: peer.id)
        let snap = try engine.reading(bytes) {
            let snap = try JSONDecoder().decode(Snap.self, from: bytes)
            guard snap.groupID == nil, snap.senderID == peer.id, snap.recipientID == me.id,
                  ChatPacket.lastsOneDay(issuedAt: snap.issuedAt, expiresAt: snap.expiresAt)
            else { throw Snap.Failure.invalidDescriptor }
            guard snap.messageID == delivery, snap.fits(envelope, picture: picture),
                  try ChatPacket.checkWindow(issuedAt: snap.issuedAt, expiresAt: snap.expiresAt,
                                             relayExpiry: envelope.expiresAt, now: now)
            else { throw MismatchedPacket() }
            return snap
        }
        let message = Receipt.message(sender: peer.id, id: snap.messageID)
        if receipts[message] == nil {
            recordPhoto(StoredPhoto(snap: snap, assetID: assetID), outgoing: false)
            noteDelivered(assetID, now: now)
            receipts[message] = snap.expiresAt
        }
        records = try engine.records()
        receipts[.delivery(sender: peer.id, id: delivery)] = snap.expiresAt
    }
}

private extension LocalState {
    /// Leaves a photo or video for later, or for good if only a friend could have sent it. One for a group
    /// would go too if it came without its receipt, as nobody opens it to see. The relay always sends the
    /// receipt that it stored, so that doesn't happen.
    mutating func deferDirect(_ entry: Exchange.Entry, now: Int64) -> Exchange.Action {
        guard refusesDirect(from: entry.sender, now: now) else { return .deferContent }
        settle(.delivery(sender: entry.sender, id: entry.deliveryID), until: entry.expiresAt)
        return .skip
    }

    /// Leaves what a member sent for the end of this sync. If the group has another key for them than this
    /// phone, no sync helps until one of the two changes, so it waits longer each time.
    mutating func deferGroup(_ group: UUID, _ entry: Exchange.Entry, now: Int64) -> Exchange.Action {
        guard let contact = contacts[entry.sender], let member = groups[group]?.roster.member(entry.sender),
              member.card != contact.card else { return .deferContent }
        putOff(.delivery(sender: entry.sender, id: entry.deliveryID), until: entry.expiresAt, now: now)
        return .skip
    }

    func canFinishFetch(_ account: Account, peer: UUID, pin: Contact?) -> Bool {
        let current = contacts[peer]
        return isCurrentAccount(account) && current?.card == pin?.card && current?.changed != true
            && current?.suspensionGeneration == pin?.suspensionGeneration
    }

    func inboxAction(_ entry: Exchange.Entry, ready: Set<UUID>, now: Int64) -> Exchange.Action {
        let peer = entry.sender
        guard entry.expiresAt > now, peer != account?.card.id else { return .skip }
        let receipt = Receipt.delivery(sender: peer, id: entry.deliveryID)
        if let end = receipts[receipt], end > now { return .acknowledge }
        if videoRejections[receipt]?.holds(at: now) == true { return .skip }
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

    /// A push takes what comes from a friend, from a member of its groups, or from someone this phone asked to be a friend.
    /// About anyone else the app decides. `ready` is nil until the pass has asked for the groups.
    func pushAction(_ entry: Exchange.Entry, ready: Set<UUID>?, now: Int64) -> Exchange.Action {
        let peer = entry.sender, known = ready ?? Set(groups.keys)
        let action = inboxAction(entry, ready: known, now: now), contact = contacts[peer]
        guard action == .fetch, contact?.canSend != true, contact?.canConfirm != true else { return action }
        // Looked at first, as a member who was asked to be a friend goes on writing to the group.
        if hasGroupPeer(peer, in: known, now: now) { return ready == nil ? .forGroup : .fetch }
        return expectsFriendControl(from: peer, now: now) ? .fetch : .skip
    }

    private func unknownAction(_ entry: Exchange.Entry, now: Int64) -> Exchange.Action {
        if entry.hasAttachment == false && hasOpenFriendInvite(now: now) { return .candidate }
        // Only its envelope says whether it was sent to a group.
        if discardsDirect(from: entry.sender, now: now) { return .fetch }
        // An older relay doesn't say whether there is a picture. With a link out, only a request is of interest.
        guard contacts[entry.sender] == nil, let picture = entry.hasAttachment, !picture || !hasFriendLink else { return .skip }
        return .candidate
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
