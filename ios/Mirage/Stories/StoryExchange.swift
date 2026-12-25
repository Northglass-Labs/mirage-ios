import Foundation
import SignalKit

/// Whether a friend gets your next story, and if not, why. The number on the screens and the limit count those
/// who are included. The story is queued for them. If there is room, it is also queued for those who seem to need
/// an update, because the relay may know of a newer Mirage (`storyFriends`).
enum StoryAccess: Equatable, Sendable {
    case included, excluded
    /// Nothing can go to them for now. They were approved a moment ago, and this phone's own answer hasn't gone out. Or
    /// they haven't answered for 30 days, and this phone has to claim another key bundle of theirs first.
    case connecting
    /// Their Mirage is too old, or hasn't been open since the update.
    case needsUpdate
    case changed
}

extension LocalState {
    func storyAccess(for contact: Contact, now: Int64) -> StoryAccess? {
        guard contact.isFriend, contact.changed || contact.canSend else { return nil }
        if storySettings.excluded.contains(contact.card.id) { return .excluded }
        if contact.changed { return .changed }
        guard storyPeers?.contains(contact.card.id) == true else { return .needsUpdate }
        return reaches(contact.card.id, now: now) ? .included : .connecting
    }

    /// Everyone who is included. Then, as far as there is room, those whose Mirage may be newer than this
    /// phone knows. The relay is asked about them just before the upload.
    private func storyFriends(now: Int64) -> [Contact] {
        func friends(_ access: StoryAccess) -> [Contact] {
            contacts.values.filter { storyAccess(for: $0, now: now) == access }.sorted { $0.card.id.relayID < $1.card.id.relayID }
        }
        let others = friends(.needsUpdate).filter { reaches($0.card.id, now: now) }
        // The relay wants all of them in the order of their IDs.
        return (friends(.included) + others).prefix(Story.friendLimit).sorted { $0.card.id.relayID < $1.card.id.relayID }
    }

    fileprivate mutating func queueStory(_ video: SealedVideo, content: StoryContent, now: Int64) throws -> Story {
        let me = try enrolled().card, friends = storyFriends(now: now)
        guard !friends.isEmpty else { throw Pairing.Failure.notReady }
        try content.validate(clearSize: video.manifest.validate())
        let expiry = now + Snap.lifetimeMilliseconds, message = UUID()
        let queued = Dictionary(uniqueKeysWithValues: friends.map { ($0.card.id, SendStatus.queued) })
        let story = Story(asset: video.assetID, author: me.id, message: message, issuedAt: now, expiresAt: expiry,
                          manifest: video.manifest, key: video.key, content: content, recipients: queued)
        // Find out now if it can't be sealed. As for a video, this packet and its session are dropped.
        let pins = Dictionary(uniqueKeysWithValues: friends.map { ($0.card.id, $0.card.identityKey) })
        let engine = SignalEngine(id: me.id, records: records, pins: pins)
        _ = try StoryPacket(story, to: friends[0].card.id, delivery: UUID()).sealed(by: engine, now: now)
        stories[video.assetID] = story
        videoOutbox[video.assetID] = VideoSend(
            sender: me, messageID: message, expiresAt: expiry, batch: nil,
            copies: friends.map { VideoSend.Copy(peer: $0.card, deliveryID: UUID()) },
            generations: Dictionary(uniqueKeysWithValues: friends.map { ($0.card.id, $0.suspensionGeneration) }),
            policy: nil, needs: .stories, deadline: expiry, progress: GroupProgress(recipients: queued)
        )
        return story
    }

    /// Fixes the audience before the relay first hears of it. From here on friends are only left out.
    mutating func settleStoryAudience(_ asset: UUID, supported: Set<UUID>, now: Int64) -> VideoSend? {
        guard var send = videoOutbox[asset], send.isStory else { return nil }
        storyPeers = (storyPeers ?? []).union(supported)
        if send.reserving != true {
            let friends = send.copies.filter { supported.contains($0.peer.id) && qualifies($0, for: send) }
                .prefix(Story.friendLimit)
            send.copies = Array(friends)
            send.progress.recipients = send.progress.recipients.filter { peer, _ in friends.contains { $0.peer.id == peer } }
            send.reserving = true
        }
        videoOutbox[asset] = send
        stories[asset]?.recipients = send.progress.recipients
        guard !send.copies.isEmpty else {
            failVideo(asset, now: now, review: true)
            return nil
        }
        return send
    }

    /// Still the friend, and the key, that the story was meant for.
    private func qualifies(_ copy: VideoSend.Copy, for send: VideoSend) -> Bool {
        guard let contact = contacts[copy.peer.id] else { return false }
        return contact.card == copy.peer && contact.suspensionGeneration == send.generations[copy.peer.id]
            && canMessage(copy.peer.id, in: .direct(copy.peer.id)) && !awaitsFriendConfirmation(copy.peer.id)
            && !storySettings.excluded.contains(copy.peer.id)
    }

    /// Losing a friend, or leaving someone out, costs only them the story, as long as it hasn't reached them.
    mutating func trimStory(_ asset: UUID) {
        guard let send = videoOutbox[asset], send.isStory else { return }
        for copy in send.active where send.progress.recipients[copy.peer.id] == .queued && !qualifies(copy, for: send) {
            dropFromStory(asset, copy.peer.id)
        }
    }

    mutating func dropFromStory(_ asset: UUID, _ peer: UUID) {
        guard var send = videoOutbox[asset], send.isStory,
              let index = send.copies.firstIndex(where: { $0.peer.id == peer }) else { return }
        send.copies[index].dropped = true
        if send.submitted {
            // They may have it already, if an answer was lost. Then its deletion still has to reach them.
            send.progress.finish(peer, status: .failed)
            if stories[asset]?.recipients?[peer] != nil { stories[asset]?.recipients?[peer] = .failed }
        } else {
            send.progress.recipients[peer] = nil
            stories[asset]?.recipients?[peer] = nil
        }
        videoOutbox[asset] = send
        // Also tells the relay to drop an upload that nobody is left for.
        if send.progress.queued == 0 { failVideo(asset, now: 0) }
    }

    /// Nothing appears if this phone has had the story before, or its author has deleted it.
    mutating func acceptStory(_ packet: StoryPacket, asset: UUID, incoming: VideoReceive) {
        let message = Receipt.message(sender: packet.sender, id: packet.messageID)
        guard receipts[message] == nil else {
            receipts[incoming.receipt] = incoming.envelope.expiresAt
            discardDownload(asset)
            return
        }
        receipts[message] = packet.expiresAt
        // The relay's copy can go a little earlier.
        stories[asset] = packet.story(asset: asset, until: min(packet.expiresAt, incoming.envelope.expiresAt))
        videoInbox[asset]?.story = true
    }

    fileprivate mutating func finishStory(_ asset: UUID, account: Account, now: Int64) throws -> SealedVideo {
        guard let item = videoInbox[asset], item.story == true, let story = stories[asset],
              try item.authorized(in: self, account: account, now: now, ready: [])
        else { throw Pairing.Failure.notReady }
        // As for a video, only this receipt lets the relay's copy be acknowledged.
        receipts[item.receipt] = item.envelope.expiresAt
        videoRejections[item.receipt] = nil
        videoInbox[asset] = nil
        return story.sealed
    }
}

extension Vault {
    /// Returns false if this download isn't a story.
    func acceptStory(_ asset: UUID, account: Account, clock: SyncTime) throws -> Bool {
        guard try inspect({ state, _ in state.videoInbox[asset]?.story == true }) else { return false }
        try transaction(promotingDownload: asset) { state in
            ((), try state.finishStory(asset, account: account, now: clock.milliseconds))
        }
        return true
    }
}

extension Exchange {
    /// Takes ownership of the newly sealed staging directory, including on failure. Needs no connection.
    func postStory(_ media: SealedVideo, content: StoryContent, now: Date = Date()) async throws -> Story {
        try await vault.transaction(publishingVideo: media) { state in
            try Task.checkCancellation()
            return try state.queueStory(media, content: content, now: Int64(now.timeIntervalSince1970 * 1000))
        }
    }

    /// Loads a story that someone waits for. It keeps its turn from part to part, and a sync that waits gets one
    /// only once that has taken `videoTime`. If nobody watches any more, the syncs finish the story. Looking
    /// `ahead` to one that nobody has opened yet makes way after each part, and leaves them nothing to finish.
    func loadStory(_ reference: ItemReference, now: Date = Date(), ahead: Bool = false,
                   progress: @Sendable (Double) -> Void = { _ in }) async throws {
        let clock = SyncTime(now)
        // What is here already doesn't wait for a sync that is busy.
        guard try await !vault.inspect({ state, _ in
            state.story(reference).map { state.videoAssets[$0.asset] != nil } == true
        }) else { return }
        try Task.checkCancellation()
        await enter()
        defer { leave() }
        var end = ContinuousClock.now + videoTime
        while true {
            let (account, asset) = try await vault.transaction { state -> (Account, UUID?) in
                guard let story = state.story(reference), state.canWatch(story) else { throw Viewer.Failure.unavailable }
                guard state.videoAssets[story.asset] == nil else { return (try state.enrolled(), nil) }
                guard state.videoInbox[story.asset] != nil else { throw Viewer.Failure.unavailable }
                if !ahead, story.wanted != true { state.stories[story.asset]?.wanted = true }
                return (try state.enrolled(), story.asset)
            }
            guard let asset else { return }
            // A sync can take a while, and whoever waited may be gone. What they opened is marked by now,
            // so the next sync loads it.
            try Task.checkCancellation()
            let part = try await VideoTransfer(vault: vault, relay: relay, ready: []).load(asset, account: account, clock: clock)
            progress(part)
            try Task.checkCancellation()
            // What is complete can be shown, so it doesn't wait for anybody.
            if part < 1, ahead || (!waiting.isEmpty && .now >= end) {
                leave()
                await enter()
                end = .now + videoTime
            }
        }
    }
}
