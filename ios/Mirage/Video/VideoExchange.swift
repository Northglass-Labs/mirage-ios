import Foundation
import SignalKit

struct VideoMetadata: Sendable {
    let quality: VideoQuality
    let durationMS: Int
    let hasAudio: Bool
}

extension Relay {
    func videoSupport(_ peers: [UUID]) async throws -> Bool {
        struct Query: Encodable { let version = 1; let ids: [String] }
        struct Reply: Decodable { let supported: [String]? }
        let ids = peers.map(\.relayID)
        guard ids.count <= 16, Set(ids).count == ids.count else { throw Relay.Failure.invalidResponse }
        do {
            let reply = try await post(.videoCapability, Query(ids: ids), as: Reply.self)
            return reply.supported == ids
        } catch Relay.Failure.status(404) { return false }
    }
}

private struct VideoAudience: Equatable, Sendable {
    let sender: Card
    let peers: [Card]
    let generations: [UUID: UUID]
    let policy: ChatPolicy
    let group: GroupAudience?

    init(in state: LocalState, thread: ConversationID, expected: GroupAudience?) throws {
        let owner = try state.enrolled().card
        sender = owner
        group = expected
        switch thread {
        case .direct(let id):
            guard expected == nil, let contact = state.contacts[id], state.canTransferVideo(to: id)
            else { throw Pairing.Failure.notReady }
            peers = [contact.card]
            policy = contact.policy
        case .group(let id):
            guard let expected, expected == (try state.audience(for: id)) else { throw GroupService.Failure.conflict }
            peers = expected.recipients(excluding: owner.id).map(\.card)
            policy = expected.policy
        }
        guard (1...15).contains(peers.count) else { throw Pairing.Failure.notReady }
        var pins: [UUID: UUID] = [:]
        for peer in peers {
            guard let contact = state.contacts[peer.id], contact.card == peer else { throw Pairing.Failure.identityChanged }
            pins[peer.id] = contact.suspensionGeneration
        }
        generations = pins
    }

    func context(message: UUID, owner: UUID) throws -> GroupMessageContext? {
        guard let group else { return nil }
        guard let author = group.member(sender.id), let target = group.member(owner)
        else { throw GroupService.Failure.conflict }
        return GroupMessageContext(groupID: group.id, revision: group.revision, messageID: message,
                                   sender: author, owner: target)
    }
}

/// Keep the exact reviewed audience and its uninterrupted viewing grant across sealing.
struct VideoPreflight: Sendable {
    fileprivate let account: Account
    fileprivate let thread: ConversationID
    fileprivate let audience: VideoAudience
    fileprivate let access: ViewingAccess
    fileprivate let vault: Vault
}

extension Exchange {
    func preflightVideo(to thread: ConversationID, audience: GroupAudience?) async throws -> VideoPreflight {
        let review = try await vault.inspect { state, vault in
            let recipients = try VideoAudience(in: state, thread: thread, expected: audience)
            return VideoPreflight(account: try state.enrolled(), thread: thread, audience: recipients,
                                  access: vault.viewingAccess(for: thread), vault: vault)
        }
        let supported = try await relay.authenticated(review.account).videoSupport(review.audience.peers.map(\.id))
        try await vault.inspect { state, _ in try state.requireCurrentAccount(review.account) }
        guard review.access.isValid else { throw Pairing.Failure.identityChanged }
        guard supported else { throw VideoTransfer.Failure.unsupported }
        return review
    }

    func supportsVideo(to thread: ConversationID, audience: GroupAudience? = nil) async throws -> Bool {
        do {
            _ = try await preflightVideo(to: thread, audience: audience)
            return true
        } catch VideoTransfer.Failure.unsupported { return false }
    }

    /// Takes ownership of the newly sealed staging directory, including on failure.
    func sendVideo(_ video: SealedVideo, draft: VideoMetadata, to thread: ConversationID, playback: VideoPlayback,
                   retention: Retention, expectedPolicy: ChatPolicy?, audience: GroupAudience?) async throws -> UUID {
        let review: VideoPreflight
        do {
            review = try await preflightVideo(to: thread, audience: audience)
        } catch {
            try? FileManager.default.removeItem(at: vault.videoFiles.staging.appending(path: video.assetID.uuidString))
            throw error
        }
        return try await sendVideo(video, draft: draft, reviewed: review, playback: playback,
                                   retention: retention, expectedPolicy: expectedPolicy)
    }

    /// Publication is local. Reservation and admission recheck relay-side capabilities.
    func sendVideo(_ video: SealedVideo, draft: VideoMetadata, reviewed review: VideoPreflight,
                   playback: VideoPlayback, retention: Retention, expectedPolicy: ChatPolicy?) async throws -> UUID {
        try await vault.transaction(publishingVideo: video) { state in
            try Task.checkCancellation()
            try state.requireCurrentAccount(review.account)
            guard review.vault === vault, review.access.isValid else { throw Pairing.Failure.identityChanged }
            let current = try VideoAudience(in: state, thread: review.thread, expected: review.audience.group)
            if retention == .saved, current.policy != expectedPolicy { throw Failure.policyChanged }
            guard current == review.audience else { throw Pairing.Failure.identityChanged }
            return try state.queueVideo(video, draft: draft, review: current, playback: playback, retention: retention)
        }
    }
}

extension LocalState {
    // The same card can be enrolled with a different credential while a relay
    // request is in flight. Only the initiating account may use its result.
    func requireCurrentAccount(_ expected: Account) throws {
        guard isCurrentAccount(expected) else { throw Pairing.Failure.identityChanged }
    }

    // Central gate for direct transfers, including resumed reservations and final admission.
    func canTransferVideo(to peer: UUID) -> Bool {
        canMessage(peer, in: .direct(peer))
    }

    fileprivate mutating func queueVideo(_ video: SealedVideo, draft: VideoMetadata, review: VideoAudience,
                                         playback: VideoPlayback, retention: Retention) throws -> UUID {
        let me = review.sender, id = video.assetID, message = UUID()
        let now = Int64(Date().timeIntervalSince1970 * 1000), expiry = now + Snap.lifetimeMilliseconds
        let policy = retention == .saved ? review.policy : nil
        let pins = Dictionary(uniqueKeysWithValues: review.peers.map { ($0.id, $0.identityKey) })
        let engine = SignalEngine(id: me.id, records: records, pins: pins)
        var copies: [VideoSend.Copy] = []
        var targets: [UUID: OpenTarget] = [:]
        var entries: [GroupEntry] = []
        for peer in review.peers {
            let context = try review.context(message: message, owner: peer.id)
            guard let generation = review.generations[peer.id] else { throw Pairing.Failure.identityChanged }
            let token = UUID()
            targets[peer.id] = OpenTarget(token: token, generation: generation, period: context?.owner.period)
            let descriptor = VideoDescriptor(manifest: video.manifest, key: video.key, sender: me, recipient: peer,
                                             context: context, messageID: message, deliveryID: UUID(), issuedAt: now,
                                             expiresAt: expiry, quality: draft.quality, hasAudio: draft.hasAudio,
                                             durationMS: draft.durationMS, retention: retention, playback: playback,
                                             policy: policy, openToken: token)
            try descriptor.validate(sender: me, recipient: peer, context: context, now: now)
            let packet = try engine.seal(JSONEncoder().encode(descriptor), to: peer.id)
            guard (1...65_536).contains(packet.bytes.count) else { throw Relay.Failure.status(413) }
            let copy = VideoSend.Copy(peer: peer, deliveryID: descriptor.deliveryID, packet: ControlPacket(packet))
            if let context {
                let envelope = copy.envelope(video.manifest, expiry: expiry)
                entries.append(GroupEntry(recipient: GroupParticipant(context.owner), deliveryID: copy.deliveryID,
                                          digest: try envelope.digest(sender: me.id)))
            }
            // One authorized copy for the author. The history context below owns its viewing grant.
            if retention == .saved, copies.isEmpty { videos[id] = descriptor }
            copies.append(copy)
        }
        records = try engine.records()
        let progress = GroupProgress(recipients: Dictionary(uniqueKeysWithValues: review.peers.map { ($0.id, .queued) }))
        let content = ChatItem.Content.video(retention: retention, playback: playback, durationMS: draft.durationMS)
        let temporary = retention == .saved ? nil : Date(timeIntervalSince1970: Double(expiry) / 1000)
        let batch: GroupBatch?
        if let context = try review.context(message: message, owner: me.id) {
            batch = GroupBatch(groupID: context.groupID, revision: context.revision,
                               sender: GroupParticipant(context.sender), messageID: message, expiresAt: expiry,
                               expectedPolicy: policy.map(PolicyStamp.init), verificationPeer: nil, entries: entries)
            recordGroup(content, context: context, id: id, issuedAt: now, policy: policy, progress: progress,
                        temporaryExpiry: temporary)
        } else {
            batch = nil
            let peer = review.peers[0].id
            record(content, id: id, peer: peer, issuedAt: now, outgoing: true, policy: policy, temporaryExpiry: temporary)
            statuses[message] = SendRecord(recipient: peer, issuedAt: now, status: .queued,
                                           assetID: retention == .saved ? id : nil)
        }
        history[id]?.openTargets = targets
        videoOutbox[id] = VideoSend(sender: me, messageID: message, expiresAt: expiry, batch: batch, copies: copies,
                                    generations: review.generations, policy: policy, deadline: expiry, progress: progress)
        return message
    }

    mutating func removeVideo(assetID: UUID) {
        videos[assetID] = nil
        if history[assetID]?.temporaryExpiry == nil {
            history[assetID] = nil
            pendingOpens?[assetID] = nil
        }
        for (message, record) in statuses where record.assetID == assetID { statuses[message]?.assetID = nil }
        if videoOutbox[assetID] == nil { videoAssets[assetID] = nil }
    }
}

struct RejectedVideo: Codable, Sendable {
    let deadline: Int64
    var digest: Data?
    var retry = VideoRetry()
}

struct VideoReceive: Codable, Sendable {
    let sender: Card
    let generation: UUID
    let owner: Card
    let deliveryID: UUID
    let envelope: Envelope
    var retry = VideoRetry()

    var receipt: Receipt { .delivery(sender: sender.id, id: deliveryID) }
    var packet: Packet { Packet(kind: envelope.kind, bytes: envelope.packet) }

    func authorized(in state: LocalState, account: Account, now: Int64, ready: Set<UUID>) throws -> Bool {
        try state.requireCurrentAccount(account)
        guard account.card == owner, envelope.expiresAt > now,
              state.receipts[receipt] == nil, let contact = state.contacts[sender.id],
              contact.card == sender, !contact.changed, generation == contact.suspensionGeneration else { return false }
        if let receipt = envelope.group {
            guard let group = state.groups[receipt.groupID], !group.active || ready.contains(receipt.groupID)
            else { return false }
            return try group.authorize(envelope, receipt: receipt, me: owner, contact: contact, now: now) != nil
        }
        return state.canTransferVideo(to: sender.id)
    }
}

extension LocalState {
    /// Return true to try again after later confirmation or group timer controls.
    mutating func queueDownload(_ envelope: Envelope, from peer: UUID, deliveryID: UUID, owner: Card,
                                manifest: VideoManifest, now: Int64, ready: Set<UUID>) throws -> Bool {
        let account = try enrolled()
        guard let contact = contacts[peer], !contact.changed, contact.card.id == peer,
              account.card == owner, envelope.expiresAt > now else { return false }
        let incoming = VideoReceive(sender: contact.card, generation: contact.suspensionGeneration, owner: owner,
                                    deliveryID: deliveryID, envelope: envelope)
        guard receipts[incoming.receipt] == nil, !videoInbox.values.contains(where: { $0.receipt == incoming.receipt })
        else { return false }
        if var rejection = videoRejections[incoming.receipt] {
            guard rejection.retry.after <= now, rejection.deadline == envelope.expiresAt else { return false }
            // A corrected envelope may recover, but never fetch every part
            // again for the very same rejected packet and manifest.
            if let digest = rejection.digest, digest == (try envelope.digest(sender: peer)) {
                rejection.retry.wait(now: now, minimum: 60_000)
                videoRejections[incoming.receipt] = rejection
                return false
            }
        }
        guard try incoming.authorized(in: self, account: account, now: now, ready: ready) else { return true }
        guard try checkIdentity(incoming.packet, from: peer) else { return false }
        let id = UUID()
        videoDownloads[id] = manifest
        videoInbox[id] = incoming
        return false
    }

    mutating func discardDownload(_ id: UUID) {
        videoInbox[id] = nil
        videoDownloads[id] = nil
    }

    mutating func rejectDownload(_ id: UUID, now: Int64, permanent: Bool = false,
                                 invalidEnvelope: Bool = false) throws {
        guard let item = videoInbox[id] else { return }
        let key = item.receipt
        var rejection = videoRejections[key] ?? RejectedVideo(deadline: item.envelope.expiresAt)
        if permanent {
            rejection.retry.after = rejection.deadline
        } else {
            rejection.retry.wait(now: now, minimum: 60_000)
            rejection.digest = invalidEnvelope ? try item.envelope.digest(sender: item.sender.id) : nil
        }
        videoRejections[key] = rejection
        discardDownload(id)
    }

    /// No network boundary inside this transaction. Any failed check, including
    /// authentication of the last staged part, discards the speculative ratchet.
    mutating func openVideo(_ id: UUID, account: Account, now: Int64, ready: Set<UUID>) throws -> (VideoDescriptor, Receipt) {
        guard let incoming = videoInbox[id], try incoming.authorized(in: self, account: account, now: now, ready: ready),
              let manifest = videoDownloads[id] else { throw Pairing.Failure.notReady }
        let peer = incoming.sender.id, me = incoming.owner
        let engine = SignalEngine(id: me.id, records: records, pins: [peer: incoming.sender.identityKey])
        let clear = try engine.open(incoming.packet, from: peer)
        let descriptor = try JSONDecoder().decode(VideoDescriptor.self, from: clear)
        let context: GroupMessageContext?
        let message: Receipt
        if let receipt = incoming.envelope.group {
            guard let group = groups[receipt.groupID],
                  let grant = try group.authorize(incoming.envelope, receipt: receipt, me: me,
                                                  contact: contacts[peer], now: now),
                  descriptor.expiresAt == receipt.expiresAt,
                  descriptor.policy.map(PolicyStamp.init) == receipt.expectedPolicy
            else { throw Relay.Failure.invalidResponse }
            if let policy = descriptor.policy, PolicyStamp(policy) == PolicyStamp(group.roster.policy),
               policy != group.roster.policy { throw ChatPacket.Failure.invalidPolicy }
            context = grant
            message = .group(id: receipt.groupID, sender: receipt.sender, message: receipt.messageID)
        } else {
            context = nil
            message = .message(sender: peer, id: descriptor.messageID)
        }
        try descriptor.validate(sender: incoming.sender, recipient: me, context: context, now: now)
        guard descriptor.deliveryID == incoming.deliveryID, descriptor.manifest == manifest,
              ChatPacket.validWindow(issuedAt: descriptor.issuedAt, expiresAt: descriptor.expiresAt,
                                     relayExpiry: incoming.envelope.expiresAt, now: now)
        else { throw VideoDescriptor.Failure.invalidDescriptor }
        records = try engine.records()
        receipts[incoming.receipt] = descriptor.expiresAt
        videoRejections[incoming.receipt] = nil
        return (descriptor, message)
    }

    mutating func acceptVideo(_ descriptor: VideoDescriptor, message: Receipt, id: UUID, deadline: Int64) {
        let content = ChatItem.Content.video(retention: descriptor.retention, playback: descriptor.playback,
                                             durationMS: descriptor.durationMS)
        let expiry = descriptor.retention == .saved ? nil : Date(timeIntervalSince1970: Double(deadline) / 1000)
        if let context = descriptor.context {
            recordGroup(content, context: context, id: id, issuedAt: descriptor.issuedAt, policy: descriptor.policy,
                        verifiedSender: contacts[descriptor.sender.id], temporaryExpiry: expiry)
        } else {
            record(content, id: id, peer: descriptor.sender.id, issuedAt: descriptor.issuedAt,
                   outgoing: false, policy: descriptor.policy, temporaryExpiry: expiry)
        }
        videos[id] = descriptor
        if let token = descriptor.openToken { rememberOpenToken(token, for: id, from: descriptor.sender.id) }
        receipts[message] = descriptor.expiresAt
        videoInbox[id] = nil
    }
}

extension Vault {
    func acceptDownload(_ id: UUID, account: Account, clock: SyncTime, ready: Set<UUID>) throws {
        do {
            try transaction(promotingDownload: id) { state in
                let (descriptor, message) = try state.openVideo(id, account: account, now: clock.milliseconds, ready: ready)
                guard state.receipts[message] == nil else { throw VideoTransfer.Failure.duplicate }
                guard let deadline = state.videoInbox[id]?.envelope.expiresAt else { throw Pairing.Failure.notReady }
                state.acceptVideo(descriptor, message: message, id: id, deadline: deadline)
                return ((), SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: id))
            }
        } catch VideoTransfer.Failure.duplicate {
            // A fresh Signal seal of a spent logical message advances only its
            // session and receipts. It must never restore a view or asset.
            try transaction { state in
                let (descriptor, message) = try state.openVideo(id, account: account, now: clock.milliseconds, ready: ready)
                guard let spent = state.receipts[message] else { throw Relay.Failure.invalidResponse }
                let video = SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: id)
                try VideoParts.authenticate(video, in: videoFiles.staging)
                state.receipts[message] = max(spent, descriptor.expiresAt)
                state.discardDownload(id)
            }
        }
    }
}
