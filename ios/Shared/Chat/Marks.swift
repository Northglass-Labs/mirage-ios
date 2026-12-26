import Foundation
import SignalKit

/// What became of an item on someone's phone, and when by that phone's clock.
struct ItemMark: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable { case delivered, seen }

    let item: ItemReference
    let stage: Stage
    let at: Int64
}

/// When an item reached one person, and when they read or opened it.
struct ItemTimes: Codable, Equatable, Sendable {
    var delivered: Int64?
    var seen: Int64?
}

/// Everything one person still has to be told about one chat. It travels in a single packet.
struct PendingMarks: Codable, Equatable, Sendable {
    struct Delivery: Codable, Equatable, Sendable {
        let id: UUID
        let expiresAt: Int64
        let marks: [ItemMark]
        var icon: GroupEmoji?
        var tellsName: Bool?
        let packet: ControlPacket

        /// It says nothing but that items arrived, besides the username that a sync puts in every packet.
        var isOnlyDelivered: Bool { icon == nil && tellsName != true && marks.allSatisfy { $0.stage == .delivered } }
    }

    /// Far below the size of a packet.
    static let limit = 60
    static let lifetime: Int64 = 7 * 86_400_000
    let peer: UUID
    // A packet sealed before a suspension belongs to a discarded session.
    let generation: UUID
    let thread: ConversationID
    var waiting: [ItemMark] = []
    var icon: GroupEmoji?
    /// This person hasn't heard the current username. A sync puts it in every packet, but this makes one go.
    var tellsName: Bool?
    var sending: Delivery?
    var retry: VideoRetry?

    var isEmpty: Bool { waiting.isEmpty && icon == nil && tellsName != true && sending == nil }

    static func key(_ peer: UUID, in thread: ConversationID) -> String {
        switch thread {
        case .direct: "direct/" + peer.relayID
        case .group(let id): "group/\(id.relayID)/\(peer.relayID)"
        }
    }

    mutating func add(_ mark: ItemMark) {
        guard !(waiting + (sending?.marks ?? [])).contains(where: { $0.item == mark.item && $0.stage == mark.stage })
        else { return }
        waiting.append(mark)
    }

    /// The packet can't be sent any more, or stored nothing. Its marks go with the next one.
    mutating func unseal() {
        waiting = (sending?.marks ?? []) + waiting
        icon = icon ?? sending?.icon
        tellsName = tellsName ?? sending?.tellsName
        sending = nil
    }
}

/// An authentic mark for an item that this phone can't judge yet.
struct HeldMark: Codable, Equatable, Sendable {
    static let limit = 200
    let peer: UUID
    let generation: UUID
    let thread: ConversationID
    let mark: ItemMark
    let until: Int64
}

extension ChatItem {
    /// A limited view. Everyone in the chat may know who opened it.
    var isSnap: Bool {
        switch content {
        case .photo(let retention, _), .video(let retention, _, _): retention != .saved
        case .text, .setting, .savedNotice: false
        }
    }

    /// The people who read or opened this, the first one first. For an item from someone else, only
    /// those who opened a snap are known.
    var readers: [(id: UUID, at: Int64?)] {
        guard !isNotice else { return [] }
        var times = (marks ?? [:]).filter { $0.value.seen != nil }.mapValues(\.seen)
        for person in openedBy ?? [] where times[person] == nil { times[person] = .some(nil) }
        return times.map { (id: $0.key, at: $0.value) }.sorted {
            ($0.at ?? .min, $0.id.uuidString) < ($1.at ?? .min, $1.id.uuidString)
        }
    }

    /// The people whose phone has this, without those who read it.
    var receivers: [(id: UUID, at: Int64)] {
        guard outgoing, !isNotice else { return [] }
        let read = Set(readers.map(\.id))
        return (marks ?? [:]).compactMap { person, times in
            guard let at = times.delivered, !read.contains(person) else { return nil }
            return (id: person, at: at)
        }
        .sorted { ($0.at, $0.id.uuidString) < ($1.at, $1.id.uuidString) }
    }

    /// How far a sent item got. In a group, the furthest of any member.
    enum Stage: String, Sendable { case sending, sent, delivered, read, failed }

    var stage: Stage? {
        guard let status else { return nil }
        if status == .failed { return .failed }
        if status == .queued { return .sending }
        if !readers.isEmpty { return .read }
        if !receivers.isEmpty { return .delivered }
        return status == .sent ? .sent : .sending
    }
}

extension LocalState {
    /// Mirage has this item now. Only its author hears of it.
    mutating func noteDelivered(_ id: UUID, now: Int64) {
        guard let item = history[id], !item.outgoing, !item.isNotice, let author = item.author else { return }
        queueMark(.delivered, for: item, to: [author], now: now)
    }

    /// Photos and videos tell their author with an open receipt.
    mutating func noteRead(_ item: ChatItem, now: Int64) {
        guard case .text = item.content, !item.outgoing, let author = item.author else { return }
        queueMark(.seen, for: item, to: [author], now: now)
    }

    /// Tells the rest of the group who opened a snap. Its author gets the open receipt.
    mutating func tellGroup(opened item: ChatItem, now: Int64) {
        guard item.isSnap, !item.outgoing, let group = item.group, let me = account?.card.id,
              let members = groups[group.groupID]?.roster.members.map(\.id) else { return }
        let others = members.filter { $0 != me && $0 != group.sender.id && shares(item, with: $0) }
        queueMark(.seen, for: item, to: others, now: now)
    }

    private mutating func queueMark(_ stage: ItemMark.Stage, for item: ChatItem, to people: [UUID], now: Int64) {
        guard let reference = item.reference else { return }
        for person in people {
            tell(person, in: item.conversation) { $0.add(ItemMark(item: reference, stage: stage, at: now)) }
        }
    }

    mutating func tell(_ person: UUID, in thread: ConversationID, _ change: (inout PendingMarks) -> Void) {
        guard let generation = contacts[person]?.suspensionGeneration else { return }
        let key = PendingMarks.key(person, in: thread)
        var pending = pendingMarks?[key] ?? PendingMarks(peer: person, generation: generation, thread: thread)
        if pending.generation != generation {
            pending = PendingMarks(peer: person, generation: generation, thread: thread)
        }
        change(&pending)
        if pendingMarks == nil { pendingMarks = [:] }
        pendingMarks?[key] = pending
    }

    mutating func pruneMarks(now: Int64) {
        for (key, var pending) in pendingMarks ?? [:] {
            if let sending = pending.sending, sending.expiresAt <= now { pending.unseal() }
            pending.waiting.removeAll { $0.at + PendingMarks.lifetime <= now }
            if let icon = pending.icon, icon.at + PendingMarks.lifetime <= now { pending.icon = nil }
            let lost = contacts[pending.peer]?.suspensionGeneration != pending.generation
                || !canMessage(pending.peer, in: pending.thread)
            pendingMarks?[key] = lost || pending.isEmpty ? nil : pending
        }
        heldMarks?.removeAll { $0.until <= now }
    }

    /// Everyone for whom this phone has sealed something that hasn't gone out, as far as it knows. Each receipt begins
    /// another turn of the conversation, and Signal keeps the keys of only five. So the receipts that overtake such a
    /// packet can make it impossible to open. Whatever keeps a packet until the relay has it belongs here.
    var unsentRecipients: Set<UUID> {
        var people = Set(contacts.filter { !$0.value.outbox.isEmpty }.keys)
        people.formUnion(friendOutbox.values.map(\.peer.id))
        people.formUnion(groups.values.flatMap(\.pendingConfirmations).map(\.confirmation.proof.recipient.id))
        for change in (pendingGroupChanges ?? [:]).values {
            people.formUnion((change.request.copies ?? [:]).keys.compactMap(UUID.init(uuidString:)))
        }
        for send in groupOutbox.values {
            people.formUnion(send.progress.recipients.filter { $0.value == .queued }.keys)
        }
        for send in videoOutbox.values {
            let sealed = send.copies.filter { $0.packet != nil }.map(\.peer.id)
            people.formUnion(sealed.filter { send.progress.recipients[$0] == .queued })
        }
        people.formUnion((pendingOpens ?? [:]).filter { $0.value.packet != nil }.compactMap { history[$0.key]?.author })
        people.formUnion((pendingEvents ?? [:]).values.filter { $0.packet != nil }.map(\.peer))
        people.formUnion((pendingMarks ?? [:]).values.filter { $0.sending?.isOnlyDelivered == false }.map(\.peer))
        return people
    }

    /// Whether `prepareMarks` would have something for a push, if the groups are as this phone knows them.
    func hasDeliveredToSend(except people: Set<UUID>, now: Int64) -> Bool {
        (pendingMarks ?? [:]).values.contains { pending in
            (pending.sending != nil || pending.waiting.contains { $0.stage == .delivered })
                && !people.contains(pending.peer) && canTell(pending, onlyDelivered: true, now: now)
        }
    }

    /// A sync first tries to send whatever else is sealed for them, and a push doesn't, so it mustn't overtake that.
    private func canTell(_ pending: PendingMarks, onlyDelivered: Bool, now: Int64) -> Bool {
        pending.retry?.isOver(at: now) != false
            && contacts[pending.peer]?.suspensionGeneration == pending.generation
            && build7Peers?.contains(pending.peer) == true && canMessage(pending.peer, in: pending.thread)
            && reaches(pending.peer, now: now) && !(onlyDelivered && unsentRecipients.contains(pending.peer))
    }

    /// `onlyDelivered` is for a push, which says nothing but that items arrived. The rest of what is pending stays as it is.
    mutating func prepareMarks(_ key: String, account: Account, ready: Set<UUID>, now: Int64,
                               onlyDelivered: Bool = false) throws -> Envelope? {
        guard isCurrentAccount(account), var pending = pendingMarks?[key], let contact = contacts[pending.peer],
              canTell(pending, onlyDelivered: onlyDelivered, now: now) else { return nil }
        var groupID: UUID?
        if case .group(let group) = pending.thread {
            groupID = group
            guard ready.contains(group), groups[group]?.pendingConfirmations.contains(where: {
                $0.confirmation.proof.recipient.id == pending.peer
            }) == false else { return nil }
        }
        // One sealed while this phone's clock was ahead can end too late for the relay. It never took that one.
        if let sending = pending.sending, sending.expiresAt > now, sending.expiresAt <= ChatPacket.latestExpiry(now: now) {
            return sending.packet.delivery(to: pending.peer, id: sending.id, expiresAt: sending.expiresAt)
        }
        pending.unseal()
        let marks = Array(pending.waiting.filter { !onlyDelivered || $0.stage == .delivered }.prefix(PendingMarks.limit))
        let icon = onlyDelivered ? nil : pending.icon, tellsName = onlyDelivered ? nil : pending.tellsName
        guard !marks.isEmpty || icon != nil || tellsName == true else { return nil }
        let event = ChatEvent(deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                              sender: account.card.id, recipient: pending.peer, groupID: groupID,
                              kind: .marks(marks, icon: icon, name: onlyDelivered ? nil : username))
        let engine = SignalEngine(id: account.card.id, records: records, pins: [pending.peer: contact.card.identityKey])
        let packet = try ControlPacket(engine.seal(event.encode(), to: pending.peer, now: now))
        records = try engine.records()
        pending.waiting.removeAll(where: marks.contains)
        if !onlyDelivered { (pending.icon, pending.tellsName) = (nil, nil) }
        pending.sending = .init(id: event.deliveryID, expiresAt: event.expiresAt, marks: marks, icon: icon,
                                tellsName: tellsName, packet: packet)
        pendingMarks?[key] = pending
        return packet.delivery(to: pending.peer, id: event.deliveryID, expiresAt: event.expiresAt)
    }

    mutating func acceptMarks(_ marks: [ItemMark], from peer: UUID, in thread: ConversationID, until: Int64,
                              now: Int64, ready: Set<UUID>) {
        guard let generation = contacts[peer]?.suspensionGeneration, marks.count <= PendingMarks.limit else { return }
        var held = heldMarks ?? []
        for mark in marks {
            let one = HeldMark(peer: peer, generation: generation, thread: thread, mark: mark, until: until)
            if !settle(one, now: now, ready: ready, arriving: nil) { held.append(one) }
        }
        // Only this person's own marks make room for each other.
        while held.count(where: { $0.peer == peer }) > HeldMark.limit {
            held.remove(at: held.firstIndex { $0.peer == peer }!)
        }
        heldMarks = held.isEmpty ? nil : held
    }

    mutating func settleMarks(now: Int64, ready: Set<UUID>, arriving: Set<UUID>? = nil) {
        guard let held = heldMarks else { return }
        let left = held.filter { !settle($0, now: now, ready: ready, arriving: arriving) }
        heldMarks = left.isEmpty ? nil : left
    }

    /// Apply a mark, or find that it never can be. Return false to keep holding it.
    private mutating func settle(_ held: HeldMark, now: Int64, ready: Set<UUID>, arriving: Set<UUID>?) -> Bool {
        let peer = held.peer, mark = held.mark
        guard held.until > now, let contact = contacts[peer], !contact.changed,
              contact.suspensionGeneration == held.generation, let me = account?.card.id else { return true }
        // Membership can't be judged from a roster that failed to refresh.
        if case .group(let id) = held.thread {
            guard groups[id]?.active != false else { return true }
            guard ready.contains(id) else { return false }
        }
        guard let item = item(mark.item, in: held.thread) else {
            // What I sent, and what they sent me, was here before the mark. A snap from someone else in the
            // group can still be on its way to this phone, long after others opened it.
            if case .direct = held.thread { return true }
            return mark.item.author == me || mark.item.author == peer
        }
        guard item.available(at: Date(timeIntervalSince1970: Double(now) / 1000)), shares(item, with: peer) else {
            return arriving?.contains(peer) == false
        }
        if item.outgoing {
            // The recipient can answer before this phone hears that the relay took the item.
            let status = delivery(of: item, to: peer)
            if status == .sent { keep(mark.stage, at: mark.at, by: peer, on: item, now: now) }
            return status != .queued
        }
        // Who read a text or a saved photo is for its author alone.
        if mark.stage == .seen, item.isSnap, peer != item.author {
            keep(.seen, at: mark.at, by: peer, on: item, now: now)
        }
        return true
    }

    /// The first time counts. Another phone's clock can't put it before the sending or in the future.
    mutating func keep(_ stage: ItemMark.Stage, at time: Int64, by person: UUID, on item: ChatItem, now: Int64) {
        let at = max(min(time, now), item.issuedAt)
        var marks = history[item.id]?.marks ?? [:]
        var times = marks[person] ?? ItemTimes()
        switch stage {
        case .delivered: times.delivered = min(times.delivered ?? at, at)
        case .seen: times.seen = min(times.seen ?? at, at)
        }
        marks[person] = times
        history[item.id]?.marks = marks
    }
}

extension Exchange {
    /// Throws only if it was cancelled. A receipt that fails goes with a later sync, and nobody needs
    /// to know. Returns the people it failed for, along with those it left out.
    /// With `onlyDelivered`, it says nothing but that items arrived, and the rest waits for a sync.
    @discardableResult
    func syncMarks(account: Account, clock: SyncTime, ready: Set<UUID>, except stuck: Set<UUID>,
                   onlyDelivered: Bool = false) async throws -> Set<UUID> {
        var stuck = stuck
        let waiting = (try? await vault.inspect { state, _ in state.pendingMarks }) ?? [:]
        // What is sealed already goes first, whichever chat it is from.
        let keys = waiting.keys.sorted { (waiting[$0]?.sending == nil ? 1 : 0, $0) < (waiting[$1]?.sending == nil ? 1 : 0, $1) }
        let client = relay.authenticated(account)
        for key in keys {
            guard let peer = waiting[key]?.peer, !stuck.contains(peer) else { continue }
            do {
                // After a long absence they need more than one packet.
                repeat { try Task.checkCancellation() }
                while try await sendMarks(key, account: account, client: client, clock: clock, ready: ready,
                                          onlyDelivered: onlyDelivered)
            } catch { stuck.insert(peer) }
        }
        try Task.checkCancellation()
        return stuck
    }

    /// Return true if a packet went out. There may be more to tell.
    private func sendMarks(_ key: String, account: Account, client: Relay, clock: SyncTime,
                           ready: Set<UUID>, onlyDelivered: Bool) async throws -> Bool {
        guard let envelope = try await vault.transaction({ state in
            try state.prepareMarks(key, account: account, ready: ready, now: clock.milliseconds,
                                   onlyDelivered: onlyDelivered)
        }) else { return false }
        var refused = false
        do {
            _ = try await client.post(.send, envelope, as: Empty.self)
        } catch Relay.Failure.status(let code) where [400, 409, 413].contains(code) {
            // A terminal rejection cannot be retried with a new Signal message.
        } catch Relay.Failure.status(429) { refused = true }
        return try await vault.transaction { [refused] state in
            guard state.isCurrentAccount(account), var pending = state.pendingMarks?[key],
                  pending.sending?.id.relayID == envelope.deliveryID else { return false }
            if refused {
                // The relay had no room and stored nothing.
                pending.unseal()
                var retry = pending.retry ?? VideoRetry()
                retry.wait(now: clock.milliseconds, minimum: 60_000)
                pending.retry = retry
            } else {
                pending.sending = nil
                pending.retry = nil
            }
            state.pendingMarks?[key] = pending.isEmpty ? nil : pending
            return !refused
        }
    }
}
