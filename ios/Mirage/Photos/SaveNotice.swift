import Foundation

enum SaveNotice {
    enum Failure: Error { case unavailable }

    /// Keep telling the sender until their phone answers, for this long after the save.
    static let attempts = 30 * Snap.lifetimeMilliseconds
    /// More than any export takes.
    static let longestSave: Int64 = 3_600_000
    /// Nobody is still telling the sender this long after they last had the item. The last delivery can
    /// take another day to arrive.
    static let memory = longestSave + attempts + Snap.lifetimeMilliseconds
    /// An unopened copy never expires. Someone who first opens it later than this can't save it, so the
    /// sender's phone can forget them. It's the longest chat timer, counted from when the item was sent.
    static let opening = Int64(ChatDuration.thirtyDays.rawValue) * 1000

    /// Answers share the 600 deliveries an hour that this phone has for everyone.
    static let answerInterval: Int64 = 3_600_000
    static let answerLimit = 100
    /// An honest phone repeats a notice a day later. This leaves room for the time each took to arrive.
    static let soonestRepeat: Int64 = 20 * 3_600_000

    static func key(_ notice: UUID) -> String { "saved/" + notice.relayID }

    static func answerKey(for peer: UUID, in thread: ConversationID) -> String {
        let scope = if case .group(let id) = thread { id.relayID } else { "direct" }
        return "savedConfirmed/\(peer.relayID)/\(scope)"
    }
}

enum SaveSupport: Sendable {
    case ready
    /// The sender's Mirage is too old to be told.
    case needsUpdate
    /// They have updated since, but an older Mirage forgets what it sent.
    case sentBeforeUpdate
    /// It was first opened so long after it was sent that the sender's phone may have forgotten it.
    case openedTooLate
    case unavailable
}

/// Saves of one item that haven't ended. Until one does, their notice isn't sent and can be withdrawn.
struct UnfinishedSave: Codable, Sendable {
    var count = 0
    // Nobody reported back by now, so the item may have been saved. Send the notice.
    var until: Int64
}

/// All that remains of a Save in chat photo or video this phone sent, once its own copy is gone.
/// The friend's copy can last longer, and saving it still has to be believed.
struct SentMedia: Codable, Equatable, Sendable {
    /// Someone it was sent to, for as long as they could still tell this phone that they saved it.
    struct Holder: Codable, Equatable, Sendable {
        let generation: UUID
        // Names the open receipt they haven't sent yet.
        var token: UUID?
        // Only ever moves earlier. Missing with No deletion, until they tell this phone.
        var until: Int64?
    }

    let thread: ConversationID
    let kind: SavedKind
    // How long each copy lasts once it's opened. Missing with No deletion.
    let timer: Int64?
    // This phone's membership of the group, and the revision it was sent in.
    let period: UUID?
    let revision: UInt64?
    var holders: [UUID: Holder] = [:]

    mutating func opened(by peer: UUID, now: Int64) {
        holders[peer]?.token = nil
        if let timer { end(peer, at: now + timer + SaveNotice.memory) }
    }

    mutating func end(_ peer: UUID, at time: Int64) {
        if let holder = holders[peer] { holders[peer]?.until = min(holder.until ?? time, time) }
    }
}

extension ChatItem {
    /// Nil unless the sender chose Save in chat.
    var savedKind: SavedKind? {
        switch content {
        case .photo(.saved, _): .photo
        case .video(.saved, _, _): .video
        case .text, .setting, .savedNotice, .photo, .video: nil
        }
    }

    /// Nil if each copy stays until it's deleted.
    fileprivate var timer: Int64? {
        policy.flatMap { $0.duration == .never ? nil : Int64($0.duration.rawValue) * 1000 }
    }
}

// MARK: On the phone that saves

extension LocalState {
    /// Only what the sender marked Save in chat, and only if they can be told.
    func saveSupport(for item: ChatItem, at now: Date) -> SaveSupport {
        guard item.savedKind != nil, item.available(at: now), canView(item) else { return .unavailable }
        if item.outgoing { return .ready }
        guard let author = item.author else { return .unavailable }
        // Build 6 kept no message ID for a direct item, so its author can't be told which one was saved.
        // It is unmarked like all the others.
        let isNamed = item.reference != nil
        guard !isNamed || shares(item, with: author), item.group.map(lasts) != false else { return .unavailable }
        guard item.timer == nil || (item.seenAt ?? now).timeIntervalSince(item.sent) * 1000 <= Double(SaveNotice.opening)
        else { return .openedTooLate }
        if isNamed, isMarked(item) { return .ready }
        return build7Peers?.contains(author) == true ? .sentBeforeUpdate : .needsUpdate
    }

    /// Its author's own word that they can be told about this item. It says nothing about what else their
    /// Mirage takes, so it never counts as knowing their version.
    private func isMarked(_ item: ChatItem) -> Bool {
        switch item.savedKind {
        case .photo: inbox.first { $0.id == item.id }?.snap.takesSaveNotices == true
        case .video: videos[item.id]?.takesSaveNotices == true
        case nil: false
        }
    }

    /// Neither person has left the group since, even to return.
    func lasts(_ membership: GroupMessageContext) -> Bool {
        groups[membership.groupID].map { membership.matches($0.roster) } == true
    }

    func canSaveToCameraRoll(_ item: ChatItem) -> Bool { saveSupport(for: item, at: Date()) == .ready }

    /// Commit this before the save starts. Nil for your own media, as nobody else needs to know.
    mutating func prepareSaveNotice(for id: UUID, now: Int64) throws -> UUID? {
        guard let item = history[id], let kind = item.savedKind,
              saveSupport(for: item, at: Date(timeIntervalSince1970: Double(now) / 1000)) == .ready
        else { throw SaveNotice.Failure.unavailable }
        if item.outgoing { return nil }
        guard let reference = item.reference, let contact = contacts[reference.author]
        else { throw SaveNotice.Failure.unavailable }
        let notice = item.saveNotice ?? UUID(), key = SaveNotice.key(notice)
        if item.saveNotice == nil {
            history[id]?.saveNotice = notice
            var events = pendingEvents ?? [:]
            events[key] = PendingEvent(peer: reference.author, generation: contact.suspensionGeneration,
                                       thread: item.conversation, kind: .saved(notice: notice, reference, kind),
                                       deliveryID: UUID(), expiresAt: now + Snap.lifetimeMilliseconds,
                                       renewUntil: now + SaveNotice.attempts, membership: item.group,
                                       save: UnfinishedSave(until: now + SaveNotice.longestSave))
            pendingEvents = events
        }
        // Without one, an earlier save has already settled that the sender is told.
        if var save = pendingEvents?[key]?.save {
            save.count += 1
            save.until = now + SaveNotice.longestSave
            pendingEvents?[key]?.save = save
        }
        return notice
    }

    /// A failure withdraws the notice, unless it may have been sent or another save needs it.
    mutating func finishSave(_ notice: UUID, succeeded: Bool, now: Int64) {
        let key = SaveNotice.key(notice)
        guard let save = pendingEvents?[key]?.save else { return }
        if succeeded {
            pendingEvents?[key]?.save = nil
            pendingEvents?[key]?.renewUntil = now + SaveNotice.attempts
        } else if save.count > 1 {
            pendingEvents?[key]?.save?.count -= 1
        } else {
            endNotice(notice)
        }
    }

    /// The app ended during a save, which may have worked. Return true if a notice can now be sent.
    mutating func releaseSaves() -> Bool {
        let unfinished = pendingEvents?.filter { $0.value.save != nil }.keys.map { $0 } ?? []
        for key in unfinished { pendingEvents?[key]?.save = nil }
        return !unfinished.isEmpty
    }

    /// Stop trying. The sender may not know, so saving again starts over.
    mutating func endNotice(_ notice: UUID) {
        pendingEvents?[SaveNotice.key(notice)] = nil
        if let item = history.values.first(where: { $0.saveNotice == notice }) { history[item.id]?.saveNotice = nil }
    }

    /// The sender knows. The item keeps its notice ID, so saving it again tells them nothing new.
    mutating func confirmNotice(_ notice: UUID, by peer: UUID, in thread: ConversationID) {
        let key = SaveNotice.key(notice)
        guard let pending = pendingEvents?[key], pending.peer == peer, pending.thread == thread else { return }
        pendingEvents?[key] = nil
    }
}

// MARK: On the phone that sent it

extension LocalState {
    /// Call this before an item leaves the history.
    mutating func rememberSent(_ item: ChatItem, now: Int64) {
        guard let message = sentMessage(item), let media = sentMedia(item, message: message, now: now),
              !media.holders.isEmpty else { return }
        if sentRecords == nil { sentRecords = [:] }
        sentRecords?[message] = media
    }

    /// Build 6 kept the message ID of a direct photo or video only in its send record.
    private func sentMessage(_ item: ChatItem) -> UUID? {
        guard item.outgoing, item.savedKind != nil else { return nil }
        return item.reference?.message ?? statuses.first { $0.value.assetID == item.id }?.key
    }

    private func sentMedia(_ message: UUID, now: Int64) -> SentMedia? {
        if let media = sentRecords?[message] { return media }
        return history.values.first { sentMessage($0) == message }.flatMap { sentMedia($0, message: message, now: now) }
    }

    private func sentMedia(_ item: ChatItem, message: UUID, now: Int64) -> SentMedia? {
        guard let kind = item.savedKind else { return nil }
        var media = SentMedia(thread: item.conversation, kind: kind, timer: item.timer,
                              period: item.group?.owner.period, revision: item.group?.revision)
        let people = item.group == nil ? [item.peer] : item.progress.map { Array($0.recipients.keys) } ?? []
        for peer in people {
            guard let contact = contacts[peer] else { continue }
            let target = item.openTargets?[peer]
            // A direct item from Build 6 doesn't say, so it counts for the friend as they are now.
            media.holders[peer] = SentMedia.Holder(generation: item.directGeneration ?? contact.suspensionGeneration,
                                                   token: target?.token, until: item.timer.map {
                item.issuedAt + SaveNotice.opening + $0 + SaveNotice.memory
            })
            if target?.opened == true || item.openedBy?.contains(peer) == true { media.opened(by: peer, now: now) }
            if let told = receipts[.save(sender: peer, message: message)] { media.end(peer, at: told) }
        }
        return media
    }

    /// An open receipt can arrive after this phone's own copy is gone.
    mutating func noteOpened(_ token: UUID, by peer: UUID, in thread: ConversationID, now: Int64) {
        guard let (message, _) = sentRecords?.first(where: {
            $0.value.thread == thread && $0.value.holders[peer]?.token == token
        }) else { return }
        sentRecords?[message]?.opened(by: peer, now: now)
    }

    /// Forget everyone who could no longer be believed, and each item that leaves nobody.
    mutating func pruneSentMedia(now: Int64) {
        sentRecords = sentRecords?.compactMapValues { media in
            var media = media
            media.holders = media.holders.filter { peer, holder in
                guard let contact = contacts[peer], !contact.changed, contact.suspensionGeneration == holder.generation,
                      holder.until.map({ $0 > now }) != false else { return false }
                return media.revision == nil || membership(of: peer, covering: media, now: now) != nil
            }
            return media.holders.isEmpty ? nil : media
        }
    }

    /// Show an authentic notice once. A false one is finished with.
    /// Return false if its sender isn't trusted yet.
    ///
    /// The item's own delivery status doesn't matter. Only its recipients ever learn its message ID,
    /// and an upload that seemed to fail may have arrived.
    mutating func acceptSave(of reference: ItemReference, _ kind: SavedKind, notice: UUID, event: ChatEvent,
                             now: Int64) -> Bool {
        let peer = event.sender
        // This phone remembers whatever could still be saved, so nothing on its way can make this true.
        guard reference.author == account?.card.id, let media = sentMedia(reference.message, now: now),
              media.thread == event.thread, media.kind == kind, let saver = contacts[peer],
              media.holders[peer]?.generation == saver.suspensionGeneration else { return true }
        var context: GroupMessageContext?
        if media.revision != nil {
            guard let last = membership(of: peer, covering: media, now: now) else { return false }
            let grant = GroupMessageContext(groupID: last.roster.id, revision: last.roster.revision, messageID: notice,
                                            sender: last.sender, owner: last.owner)
            guard grant.verified(by: saver, proofs: last.proofs) else { return false }
            context = grant
        } else {
            guard canMessage(peer, in: media.thread) else { return false }
        }

        let receipt = Receipt.save(sender: peer, message: reference.message), content = ChatItem.Content.savedNotice(kind)
        if let last = receipts[receipt].map({ $0 - SaveNotice.memory }) {
            guard now - last >= SaveNotice.soonestRepeat else { return true }
        } else {
            // Never the notice ID, which the other person chose.
            let id = UUID()
            if let context {
                recordGroup(content, context: context, id: id, issuedAt: event.issuedAt, policy: nil, verifiedSender: saver)
            } else {
                record(content, id: id, peer: peer, issuedAt: event.issuedAt, outgoing: false, policy: nil)
            }
        }
        receipts[receipt] = now + SaveNotice.memory
        sentRecords?[reference.message]?.end(peer, at: now + SaveNotice.memory)

        // Someone who left the group no longer waits for an answer, even if they returned.
        if context.map(lasts) != false, canMessage(peer, in: media.thread) {
            answer(notice, from: saver, in: media.thread, now: now)
        }
        return true
    }

    /// One answer for each person and chat lists every notice since the last one.
    private mutating func answer(_ notice: UUID, from saver: Contact, in thread: ConversationID, now: Int64) {
        let key = SaveNotice.answerKey(for: saver.card.id, in: thread)
        var events = pendingEvents ?? [:], notices: [UUID] = []
        if let old = events[key], old.generation == saver.suspensionGeneration,
           case .savedConfirmed(let waiting?) = old.kind { notices = waiting }
        guard notices.count < SaveNotice.answerLimit, !notices.contains(notice) else { return }
        events[key] = PendingEvent(peer: saver.card.id, generation: saver.suspensionGeneration, thread: thread,
                                   kind: .savedConfirmed(notices: notices + [notice]), deliveryID: UUID(),
                                   expiresAt: now + Snap.lifetimeMilliseconds, retry: events[key]?.retry)
        pendingEvents = events
    }

    /// The newest roster in which both still have the membership they had when it was sent. Someone who has left,
    /// even to return, may have saved it first, so their last one counts for as long as it does for messages.
    private func membership(of peer: UUID, covering media: SentMedia, now: Int64)
        -> (roster: GroupAudience, proofs: Set<GroupProof>, sender: GroupMember, owner: GroupMember)? {
        guard case .group(let id) = media.thread, let sent = media.revision, let group = groups[id],
              let me = account?.card else { return nil }
        let earlier = group.previous.filter { $0.expiresAt.timeIntervalSince1970 * 1000 > Double(now) }
            .reversed().map { ($0.roster, $0.proofs) }
        for (roster, proofs) in (group.active ? [(group.roster, group.proofs)] : []) + earlier {
            guard let sender = roster.member(peer), let owner = roster.member(me.id), owner.card == me,
                  owner.period == media.period, sender.startRevision <= sent, sent <= roster.revision else { continue }
            return (roster, proofs, sender, owner)
        }
        return nil
    }
}
