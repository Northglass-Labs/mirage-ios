import Foundation
import SignalKit

/// Removing a friend ends the direct chat and deletes it. The pinned card and its session stay, so that
/// a changed key is still noticed and a later friend link works from either side.
extension Contact {
    /// Groups shared when they were removed keep the trust that the friendship gave them. New ones don't get it.
    func trusted(in group: UUID) -> Bool {
        canSend || (!changed && keptGroups?.contains(group) == true)
    }
}

extension LocalState {
    /// Someone who isn't a friend can't write to this phone directly. What they send waits only while a
    /// friend request between the two is being decided.
    func refusesDirect(from peer: UUID, now: Int64) -> Bool {
        contacts[peer]?.isFriend != true && !awaitsFriendConfirmation(peer)
            && !expectsFriendControl(from: peer, now: now) && !reviewingFriendRequest(from: peer, now: now)
    }

    /// Someone removed isn't told, so what they still send directly is finished with unseen.
    func discardsDirect(from peer: UUID, now: Int64) -> Bool {
        removedFriends?.contains(peer) == true && refusesDirect(from: peer, now: now)
    }

    /// What someone may send before they are a friend: that they compared numbers with this phone, which
    /// counts once its owner does the same, or a request through a link that this phone still has.
    func mayStillAccept(_ bytes: Data, from sender: Card) -> Bool {
        if FriendControl.hasPrefix(bytes) {
            guard let control = FriendControl.decode(bytes) else { return false }
            return friendInvites?.values.contains(where: control.binding.matches) == true
        }
        guard let chat = try? JSONDecoder().decode(ChatPacket.self, from: bytes),
              case let .confirmation(senderKey, recipientKey) = chat.payload else { return false }
        return senderKey == sender.identityKey && recipientKey == account?.card.identityKey
    }

    /// The same, for someone this phone may not know. Looking changes nothing.
    func mayStillAccept(_ packet: Packet, from peer: UUID) -> Bool {
        guard let me = account?.card,
              let key = contacts[peer]?.card.identityKey ?? (try? SignalEngine.presentedKey(packet)) else { return false }
        let engine = SignalEngine(id: me.id, records: records, pins: [peer: key])
        guard let bytes = try? engine.open(packet, from: peer) else { return false }
        return mayStillAccept(bytes, from: Card(id: peer, identityKey: key))
    }

    /// A link that someone may still answer, even if this phone's clock is wrong at the moment.
    var hasFriendLink: Bool { friendInvites?.values.contains { $0.group == nil } == true }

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
        lookAgain(at: peer)
    }

    /// What was put off while this phone didn't know them may be wanted now.
    mutating func lookAgain(at peer: UUID) {
        for (receipt, rejection) in videoRejections where rejection.digest == nil && !rejection.isSettled {
            if case .delivery(peer, _) = receipt { videoRejections[receipt] = nil }
        }
    }

    /// The relay remembers this many muted people for each account.
    private static let muteLimit = 1_000

    mutating func muteStranger(_ peer: UUID, now: Int64) {
        var strangers = mutedStrangers ?? [:]
        strangers[peer] = now + 86_400_000
        if strangers.count > Self.muteLimit, let oldest = strangers.min(by: { $0.value < $1.value }) {
            strangers[oldest.key] = nil
        }
        mutedStrangers = strangers
    }

    /// People the relay should not notify about, each with the groups in which it still should.
    var silencedPeople: [UUID: Set<UUID>] {
        // Someone this phone has asked again may answer.
        let asked = Set((pendingFriendRequests ?? [:]).values.filter { $0.inviteID == nil }.map(\.issuer.id))
            .union((friendWaits ?? [:]).values.filter { $0.acceptanceID == nil }.map(\.peer.id))
        var people = Dictionary(uniqueKeysWithValues: (removedFriends ?? []).subtracting(asked).map { peer in
            (peer, Set(groups.filter { $0.value.active && $0.value.roster.member(peer) != nil }.keys))
        })
        // Until this phone knows them. The most recent ones get what the removed friends leave of the limit.
        let strangers = (mutedStrangers ?? [:]).filter { contacts[$0.key] == nil && people[$0.key] == nil }
            .sorted { ($0.value, $0.key.uuidString) > ($1.value, $1.key.uuidString) }
        for stranger in strangers.prefix(max(0, Self.muteLimit - people.count)) { people[stranger.key] = [] }
        return people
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
        typedText?[thread.rowKey()] = nil
        clearFriendControls(for: peer)

        let shared = groups.filter { _, group in
            group.roster.member(peer) != nil || group.previous.contains { $0.roster.member(peer) != nil }
        }
        // A reaction of theirs can still come from a group that both are in.
        if let chat = reactionChats?[peer], !shared.contains(where: { id, group in
            group.active && group.roster.member(peer) != nil && ConversationID.group(id).rowKey() == chat
        }) { reactionChats?[peer] = nil }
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
        // Lift mutes first, as the relay refuses more than its limit.
        let people = Set(wanted.keys).union(told.keys).filter { wanted[$0] != told[$0] }
        for peer in people.filter({ wanted[$0] == nil }) + people.filter({ wanted[$0] != nil }) {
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
