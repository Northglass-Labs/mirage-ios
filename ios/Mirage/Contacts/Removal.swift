import Foundation

/// Removing a friend ends the direct chat and deletes it. The pinned card and its session stay, so that
/// a changed key is still noticed and a later friend link works from either side.
extension Contact {
    /// Groups shared when they were removed keep the trust that the friendship gave them. New ones don't get it.
    func trusted(in group: UUID) -> Bool {
        canSend || (!changed && keptGroups?.contains(group) == true)
    }
}

extension LocalState {
    /// Someone removed isn't told, so what they still send directly is finished with unseen.
    /// It waits while a new friend request between the two is being decided.
    func discardsDirect(from peer: UUID, now: Int64) -> Bool {
        removedFriends?.contains(peer) == true && contacts[peer]?.isFriend != true
            && !expectsFriendControl(from: peer, now: now) && !reviewingFriendRequest(from: peer, now: now)
    }

    /// Whether or not the relay has confirmed the group in this sync.
    func sharesGroup(with peer: UUID, now: Int64) -> Bool {
        groups.values.contains { group in
            (group.active && group.roster.member(peer) != nil) || group.previous.contains {
                $0.expiresAt.timeIntervalSince1970 * 1000 > Double(now) && $0.roster.member(peer) != nil
            }
        }
    }

    mutating func befriend(_ peer: UUID) {
        contacts[peer]?.isFriend = true
        // Groups they kept go on meanwhile, because this friendship may still wait for a comparison.
        removedFriends?.remove(peer)
    }

    /// People the relay should not notify about, each with the groups in which it still should.
    var silencedPeople: [UUID: Set<UUID>] {
        // Someone this phone has asked again may answer.
        let asked = Set((pendingFriendRequests ?? [:]).values.filter { $0.inviteID == nil }.map(\.issuer.id))
            .union((friendWaits ?? [:]).values.filter { $0.acceptanceID == nil }.map(\.peer.id))
        return Dictionary(uniqueKeysWithValues: (removedFriends ?? []).subtracting(asked).map { peer in
            (peer, Set(groups.filter { $0.value.active && $0.value.roster.member(peer) != nil }.keys))
        })
    }

    mutating func removeFriend(_ card: Card, now: Int64) throws {
        let peer = card.id, thread = ConversationID.direct(peer)
        guard var contact = contacts[peer], contact.isFriend, contact.card == card
        else { throw Pairing.Failure.identityChanged }

        // Uploads first, so that the relay is told to drop what it already holds.
        for (id, send) in videoOutbox where send.batch == nil && !send.isStory && send.copies.contains(where: { $0.peer.id == peer }) {
            failVideo(id, now: now)
        }
        removeStories(with: peer, now: now)
        for (id, item) in videoInbox where item.groupID == nil && item.sender.id == peer { discardDownload(id) }
        var assets = Set(contact.outbox.compactMap(\.attachmentID))
        contacts[peer]?.outbox = []
        for item in history.values where item.conversation == thread {
            history[item.id] = nil
            pendingOpens?[item.id] = nil
            videos[item.id] = nil
            videoAssets[item.id] = nil
            assets.insert(item.id)
        }
        for photo in inbox where photo.snap.groupID == nil
            && (photo.snap.senderID == peer || photo.snap.recipientID == peer) { assets.insert(photo.assetID) }
        inbox.removeAll { assets.contains($0.assetID) }
        for id in assets { releaseIfUnused(id) }
        statuses = statuses.filter { $0.value.recipient != peer }
        pendingEvents = pendingEvents?.filter { $0.value.peer != peer || $0.value.thread != thread }
        heldEvents = heldEvents?.filter { $0.value.event.sender != peer || $0.value.event.thread != thread }
        pendingMarks = pendingMarks?.filter { $0.value.peer != peer || $0.value.thread != thread }
        heldMarks?.removeAll { $0.peer == peer && $0.thread == thread }
        sentRecords = sentRecords?.filter { $0.value.thread != thread }
        clearFriendControls(for: peer)

        let shared = groups.filter { _, group in
            group.roster.member(peer) != nil || group.previous.contains { $0.roster.member(peer) != nil }
        }
        let inGroups = !shared.isEmpty || history.values.contains { $0.group?.sender.id == peer }
        if !inGroups {
            friendNames?[peer] = nil
            usernames?[peer] = nil
        }
        if contact.changed, !inGroups {
            // Nothing depends on the old card any more. A new link can bring the new one.
            contacts[peer] = nil
            records.forgetSession(with: peer)
        } else {
            if contact.canSend { contact.keptGroups = Set(shared.keys) }
            contact.isFriend = false
            contact.linkConsent = nil
            contact.localVerified = false
            contact.outbox = []
            contacts[peer] = contact
        }
        removedFriends = (removedFriends ?? []).union([peer])
    }
}

extension Pairing {
    func removeFriend(_ card: Card) async throws {
        try await vault.transaction { state in
            try state.removeFriend(card, now: Int64(Date().timeIntervalSince1970 * 1000))
        }
    }
}

extension Exchange {
    private struct Mute: Encodable {
        let id: String
        let muted: Bool
        let groups: [String]?
    }

    /// The relay only holds back alerts for these people. Trying again later is enough.
    func syncMutes(client: Relay) async {
        guard let (wanted, told) = try? await vault.inspect({ state, _ in (state.silencedPeople, state.silenced ?? [:]) })
        else { return }
        for peer in Set(wanted.keys).union(told.keys) where wanted[peer] != told[peer] {
            let groups = wanted[peer]
            let mute = Mute(id: peer.relayID, muted: groups != nil, groups: groups?.map(\.relayID).sorted())
            guard (try? await client.post(.mute, mute, as: Empty.self)) != nil else { return }
            try? await vault.transaction { state in
                if state.silenced == nil { state.silenced = [:] }
                state.silenced?[peer] = groups
            }
        }
    }
}
