import Foundation
import SignalKit

struct VideoMetadata: Sendable {
    let quality: VideoQuality
    let durationMS: Int
    let hasAudio: Bool
    var caption: SnapCaption?
    var drawing: SnapDrawing?
    var marks: SnapMarks { SnapMarks(drawing: drawing, caption: caption) }
}

private struct VideoAudience: Equatable, Sendable {
    let sender: Card
    let peers: [Card]
    let generations: [UUID: UUID]
    let policy: ChatPolicy
    let group: GroupAudience?

    init(in state: LocalState, thread: ConversationID, expected: GroupAudience?, now: Int64) throws {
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
            guard let expected, expected == (try state.audience(for: id, now: now)) else { throw GroupService.Failure.conflict }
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
    fileprivate let level: Capability
}

extension Exchange {
    func preflightVideo(to thread: ConversationID, audience: GroupAudience?,
                        needs level: Capability) async throws -> VideoPreflight {
        let review = try await vault.inspect { state, vault in
            let recipients = try VideoAudience(in: state, thread: thread, expected: audience,
                                               now: Int64(Date().timeIntervalSince1970 * 1000))
            return VideoPreflight(account: try state.enrolled(), thread: thread, audience: recipients,
                                  access: vault.viewingAccess(for: thread), vault: vault, level: level)
        }
        let supported = try await relay.authenticated(review.account).videoSupport(review.audience.peers.map(\.id), needs: level)
        try await vault.inspect { state, _ in try state.requireCurrentAccount(review.account) }
        guard review.access.isValid else { throw Pairing.Failure.identityChanged }
        guard supported else { throw VideoTransfer.Failure.unsupported }
        return review
    }

    func supportsVideo(to thread: ConversationID, audience: GroupAudience? = nil,
                       needs level: Capability) async throws -> Bool {
        do {
            _ = try await preflightVideo(to: thread, audience: audience, needs: level)
            return true
        } catch VideoTransfer.Failure.unsupported { return false }
    }

    /// Takes ownership of the newly sealed staging directory, including on failure.
    func sendVideo(_ video: SealedVideo, draft: VideoMetadata, to thread: ConversationID, playback: VideoPlayback,
                   retention: Retention, expectedPolicy: ChatPolicy?, audience: GroupAudience?) async throws -> UUID {
        let review: VideoPreflight
        do {
            review = try await preflightVideo(to: thread, audience: audience, needs: draft.capability)
        } catch {
            try? FileManager.default.removeItem(at: vault.videoFiles.staging.appending(path: video.assetID.uuidString))
            throw error
        }
        return try await sendVideo(video, draft: draft, reviewed: review, playback: playback,
                                   retention: retention, expectedPolicy: expectedPolicy)
    }

    /// Publication is local. The upload checks the recipients' capabilities again before reserving.
    func sendVideo(_ video: SealedVideo, draft: VideoMetadata, reviewed review: VideoPreflight,
                   playback: VideoPlayback, retention: Retention, expectedPolicy: ChatPolicy?) async throws -> UUID {
        try await vault.transaction(publishingVideo: video) { state in
            try Task.checkCancellation()
            try state.requireCurrentAccount(review.account)
            guard review.vault === vault, review.access.isValid else { throw Pairing.Failure.identityChanged }
            guard review.level.rawValue >= draft.capability.rawValue else { throw VideoTransfer.Failure.unsupported }
            let current = try VideoAudience(in: state, thread: review.thread, expected: review.audience.group,
                                            now: Int64(Date().timeIntervalSince1970 * 1000))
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
                                             policy: policy, openToken: token, caption: draft.caption, drawing: draft.drawing)
            try descriptor.validate(sender: me, recipient: peer, context: context, now: now)
            // Find out now if it can't be sealed. The real packet is sealed after the upload,
            // so this one is dropped and the session stays as it was.
            _ = try descriptor.sealed(by: engine, now: now)
            if let context {
                entries.append(GroupEntry(recipient: GroupParticipant(context.owner), deliveryID: descriptor.deliveryID))
            }
            // One authorized copy for the author. The history context below owns its viewing grant.
            if retention == .saved, copies.isEmpty { videos[id] = descriptor }
            copies.append(VideoSend.Copy(peer: peer, deliveryID: descriptor.deliveryID, descriptor: descriptor))
        }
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
            record(content, id: id, peer: peer, issuedAt: now, outgoing: true, policy: policy, temporaryExpiry: temporary,
                   message: message)
            statuses[message] = SendRecord(recipient: peer, issuedAt: now, status: .queued,
                                           assetID: retention == .saved ? id : nil)
        }
        history[id]?.openTargets = targets
        videoOutbox[id] = VideoSend(sender: me, messageID: message, expiresAt: expiry, batch: batch, copies: copies,
                                    generations: review.generations, policy: policy, needs: draft.capability,
                                    deadline: expiry, progress: progress)
        return message
    }

    mutating func removeVideo(assetID: UUID) {
        videos[assetID] = nil
        if let item = history[assetID], item.temporaryExpiry == nil {
            rememberSent(item, now: Int64(Date().timeIntervalSince1970 * 1000))
            history[assetID] = nil
            pendingOpens?[assetID] = nil
        }
        for (message, record) in statuses where record.assetID == assetID { statuses[message]?.assetID = nil }
        if videoOutbox[assetID] == nil { videoAssets[assetID] = nil }
    }
}

struct RejectedVideo: Codable, Equatable, Sendable {
    let deadline: Int64
    var digest: Data?
    var retry = VideoRetry()

    /// Finished with, although the relay lists it until then.
    var isSettled: Bool { retry.after >= deadline }
    /// Whether to leave it alone. If this phone's clock is set back, a wait is over, but not what is settled.
    func holds(at now: Int64) -> Bool { isSettled ? retry.after > now : !retry.isOver(at: now) }

    mutating func settle() { retry.after = deadline }

    /// Wait, and longer each time. Only what is settled lasts until the end. By another clock, there may
    /// still be time.
    mutating func putOff(now: Int64) {
        retry.wait(now: now, minimum: 60_000)
        retry.after = min(retry.after, deadline - 1)
    }
}

struct VideoReceive: Codable, Equatable, Sendable {
    let sender: Card
    let generation: UUID
    let owner: Card
    let deliveryID: UUID
    let envelope: Envelope
    // What the packet said. Missing only until it's opened, including on downloads begun by Build 6.
    var descriptor: VideoDescriptor?
    /// It was a story, which `stories` has under the same ID.
    var story: Bool?
    var retry = VideoRetry()

    var isOpened: Bool { descriptor != nil || story == true }
    var receipt: Receipt { .delivery(sender: sender.id, id: deliveryID) }
    var packet: Packet { Packet(kind: envelope.kind, bytes: envelope.packet) }
    var groupID: UUID? { envelope.group?.groupID }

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

    /// Everything about an authorized video except its parts. Checked when its packet
    /// is opened, and again before it appears. Return the receipt of its logical message.
    func validate(_ descriptor: VideoDescriptor, manifest: VideoManifest, in state: LocalState, now: Int64) throws -> Receipt {
        let context: GroupMessageContext?
        let message: Receipt
        if let receipt = envelope.group {
            guard let group = state.groups[receipt.groupID],
                  let grant = try group.authorize(envelope, receipt: receipt, me: owner,
                                                  contact: state.contacts[sender.id], now: now),
                  descriptor.expiresAt == receipt.expiresAt,
                  descriptor.policy.map(PolicyStamp.init) == receipt.expectedPolicy
            else { throw MismatchedPacket() }
            // It may fit once the group has its next timer.
            if let policy = descriptor.policy, PolicyStamp(policy) == PolicyStamp(group.roster.policy),
               policy != group.roster.policy { throw MismatchedPacket() }
            context = grant
            message = .group(id: receipt.groupID, sender: receipt.sender, message: receipt.messageID)
        } else {
            context = nil
            message = .message(sender: sender.id, id: descriptor.messageID)
        }
        guard descriptor.context == context, descriptor.deliveryID == deliveryID, descriptor.manifest == manifest
        else { throw MismatchedPacket() }
        try descriptor.validate(sender: sender, recipient: owner, context: context, now: now)
        guard try ChatPacket.checkWindow(issuedAt: descriptor.issuedAt, expiresAt: descriptor.expiresAt,
                                         relayExpiry: envelope.expiresAt, now: now)
        else { throw MismatchedPacket() }
        return message
    }
}

extension LocalState {
    /// An active group's membership can't be judged from a roster that failed to refresh.
    func canJudge(_ group: UUID?, ready: Set<UUID>) -> Bool {
        guard let group, groups[group]?.active == true else { return true }
        return ready.contains(group)
    }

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
            guard !rejection.holds(at: now), rejection.deadline == envelope.expiresAt else { return false }
            // A corrected envelope may recover, but never fetch every part
            // again for the very same rejected packet and manifest.
            if let digest = rejection.digest, digest == (try envelope.digest(sender: peer)) {
                rejection.putOff(now: now)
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

    /// Drop every download this phone may no longer have. Open each packet that is still sealed
    /// once, before a conversation outruns the keys it needs. Its parts may take hours, so the
    /// session is committed now and the descriptor stays out of sight until then.
    /// A packet that Signal can't open changes no session. It's rejected, and the first error returned. So is
    /// one that only this phone's clock is against, but nothing about it is remembered. One that is opened and
    /// of no use is reported to nobody, as nothing is wrong with the connection.
    mutating func prepareDownloads(account: Account, now: Int64, ready: Set<UUID>) throws -> Error? {
        try requireCurrentAccount(account)
        var failure: Error?
        for (id, item) in videoInbox where canJudge(item.groupID, ready: ready) {
            do {
                guard try item.authorized(in: self, account: account, now: now, ready: ready),
                      let manifest = videoDownloads[id] else { revokeDownload(id); continue }
                guard !item.isOpened else { continue }
                let engine = SignalEngine(id: account.card.id, records: records,
                                          pins: [item.sender.id: item.sender.identityKey])
                let bytes = try engine.open(item.packet, from: item.sender.id)
                let story = try engine.reading(bytes) {
                    guard let story = try StoryPacket.decode(bytes) else { return nil as StoryPacket? }
                    guard item.envelope.group == nil else { throw MismatchedPacket() }
                    try story.validate(from: item.sender.id, to: account.card.id, delivery: item.deliveryID,
                                       manifest: manifest, relayExpiry: item.envelope.expiresAt, now: now)
                    return story
                }
                if let story {
                    records = try engine.records()
                    acceptStory(story, asset: id, incoming: item)
                    continue
                }
                let descriptor = try engine.reading(bytes) {
                    let descriptor = try JSONDecoder().decode(VideoDescriptor.self, from: bytes)
                    _ = try item.validate(descriptor, manifest: manifest, in: self, now: now)
                    return descriptor
                }
                records = try engine.records()
                videoInbox[id]?.descriptor = descriptor
            } catch let packet as UnusablePacket {
                records = packet.records
                discardDownload(id)
                settle(item.receipt, until: item.envelope.expiresAt)
            } catch is MismatchedPacket {
                discardDownload(id)
                putOff(item.receipt, until: item.envelope.expiresAt, now: now)
            } catch ChatPacket.Failure.wrongClock {
                discardDownload(id)
                failure = failure ?? ChatPacket.Failure.wrongClock
            } catch {
                try rejectDownload(id, now: now, invalidEnvelope: true)
                failure = failure ?? error
            }
        }
        return failure
    }

    mutating func discardDownload(_ id: UUID) {
        videoInbox[id] = nil
        videoDownloads[id] = nil
    }

    /// This phone may no longer have the video. An opened packet can't be read
    /// again, so don't fetch it while the relay still lists it.
    mutating func revokeDownload(_ id: UUID) {
        guard let item = videoInbox[id] else { return }
        stories[id] = nil
        if item.isOpened {
            var rejection = videoRejections[item.receipt] ?? RejectedVideo(deadline: item.envelope.expiresAt)
            rejection.settle()
            videoRejections[item.receipt] = rejection
        }
        discardDownload(id)
    }

    mutating func rejectDownload(_ id: UUID, now: Int64, permanent: Bool = false,
                                 invalidEnvelope: Bool = false) throws {
        guard var item = videoInbox[id] else { return }
        let key = item.receipt, opened = item.isOpened
        var rejection = videoRejections[key] ?? RejectedVideo(deadline: item.envelope.expiresAt)
        // A corrected envelope can only help a packet that was never opened.
        if permanent || (opened && invalidEnvelope) {
            rejection.settle()
        } else {
            rejection.putOff(now: now)
            rejection.digest = invalidEnvelope ? try item.envelope.digest(sender: item.sender.id) : nil
        }
        videoRejections[key] = rejection
        let manifest = videoDownloads[id]
        discardDownload(id)
        guard opened, !permanent, !invalidEnvelope else {
            stories[id] = nil
            return
        }
        // Only the parts were bad. A new local ID deletes them and keeps the descriptor.
        // The rejection keeps count, so each full attempt waits longer.
        item.retry = rejection.retry
        let next = UUID()
        videoDownloads[next] = manifest
        videoInbox[next] = item
        moveStory(id, to: next)
    }

    /// No network boundary inside this transaction. Trust, membership, expiry and the
    /// account may all have changed during the download, so check them again.
    mutating func finishDownload(_ id: UUID, account: Account, now: Int64,
                                 ready: Set<UUID>) throws -> (VideoDescriptor, Receipt) {
        guard let item = videoInbox[id], try item.authorized(in: self, account: account, now: now, ready: ready),
              let manifest = videoDownloads[id], let descriptor = item.descriptor else { throw Pairing.Failure.notReady }
        let message = try item.validate(descriptor, manifest: manifest, in: self, now: now)
        // Only this receipt lets the relay's copy be acknowledged, which deletes its parts.
        receipts[item.receipt] = descriptor.expiresAt
        videoRejections[item.receipt] = nil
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
                   outgoing: false, policy: descriptor.policy, temporaryExpiry: expiry, message: descriptor.messageID)
        }
        videos[id] = descriptor
        if let token = descriptor.openToken { rememberOpenToken(token, for: id, from: descriptor.sender.id) }
        receipts[message] = descriptor.expiresAt
        videoInbox[id] = nil
    }
}

extension Vault {
    func acceptDownload(_ id: UUID, account: Account, clock: SyncTime, ready: Set<UUID>) throws {
        guard try !acceptStory(id, account: account, clock: clock) else { return }
        do {
            try transaction(promotingDownload: id) { state in
                let (descriptor, message) = try state.finishDownload(id, account: account, now: clock.milliseconds, ready: ready)
                guard state.receipts[message] == nil else { throw VideoTransfer.Failure.duplicate }
                guard let deadline = state.videoInbox[id]?.envelope.expiresAt else { throw Pairing.Failure.notReady }
                state.acceptVideo(descriptor, message: message, id: id, deadline: deadline)
                state.noteDelivered(id, now: clock.milliseconds)
                state.settleEvents(now: clock.milliseconds, ready: ready)
                state.settleMarks(now: clock.milliseconds, ready: ready)
                return ((), SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: id))
            }
        } catch VideoTransfer.Failure.duplicate {
            // A fresh Signal seal of a spent logical message advances only its
            // receipts. It must never restore a view or asset.
            try transaction { state in
                let (descriptor, message) = try state.finishDownload(id, account: account, now: clock.milliseconds, ready: ready)
                guard let spent = state.receipts[message] else { throw Relay.Failure.invalidResponse }
                let video = SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: id)
                try VideoParts.authenticate(video, in: videoFiles.staging)
                state.receipts[message] = max(spent, descriptor.expiresAt)
                state.discardDownload(id)
            }
        }
    }
}
