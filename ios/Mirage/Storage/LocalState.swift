import Foundation
import SignalKit

struct LocalState: Codable, Sendable {
    var records = SignalRecords()
    var account: Account?
    var friendNames: [UUID: String]?
    var contacts: [UUID: Contact] = [:]
    // Older DM-only snapshots have no group collection.
    private var groupRecords: [UUID: GroupState]?
    var groupCapacity: Int?
    var pendingGroupChanges: [UUID: PendingGroupChange]?
    private var pendingGroupSends: [UUID: GroupSend]?
    var groupOutbox: [UUID: GroupSend] {
        get { pendingGroupSends ?? [:] }
        set { pendingGroupSends = newValue }
    }
    var groups: [UUID: GroupState] {
        get { groupRecords ?? [:] }
        set { groupRecords = newValue }
    }
    var inbox: [StoredPhoto] = []
    var history: [UUID: ChatItem] = [:]
    var statuses: [UUID: SendRecord] = [:]
    var receipts: [Receipt: Int64] = [:]
    var attachmentIDs: Set<UUID> = []
}

struct Card: Codable, Sendable, Hashable {
    let id: UUID
    let identityKey: Data
}

struct Account: Codable, Sendable {
    let card: Card
    let credential: Data
    var invite: Data?
    var pending: [PublicBundle]
    var generation = 0
}

struct Outgoing: Codable, Sendable, Equatable {
    let deliveryID: UUID
    let expiresAt: Int64
    let packet: Packet
    let attachmentID: UUID?
    var isConfirmation = false
}

struct Contact: Codable, Sendable {
    let card: Card
    var isFriend = false
    var changed = false
    // Every suspension rebuilds this contact, even if the original card returns.
    private(set) var suspensionGeneration = UUID()
    // These two checks are only for direct pairing.
    var localVerified = false
    var remoteVerified = false
    var policy = ChatPolicy.initial
    var outbox: [Outgoing] = []
    var pendingPhotos: [Outgoing] { outbox.filter { $0.attachmentID != nil } }
    var canConfirm: Bool { isFriend && localVerified && !changed }
    var canSend: Bool { canConfirm && remoteVerified }
}

extension Contact {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        card = try values.decode(Card.self, forKey: .card)
        changed = try values.decode(Bool.self, forKey: .changed)
        suspensionGeneration = try values.decodeIfPresent(UUID.self, forKey: .suspensionGeneration) ?? UUID()
        localVerified = try values.decode(Bool.self, forKey: .localVerified)
        remoteVerified = try values.decode(Bool.self, forKey: .remoteVerified)
        policy = try values.decode(ChatPolicy.self, forKey: .policy)
        outbox = try values.decode([Outgoing].self, forKey: .outbox)
        // Preserve verified friends and access to blocked copies in DM-only vaults.
        isFriend = try values.decodeIfPresent(Bool.self, forKey: .isFriend) ?? (localVerified || changed)
    }
}

struct StoredPhoto: Codable, Sendable, Identifiable {
    let snap: Snap
    let assetID: UUID
    var id: UUID { assetID }
}

enum SendStatus: String, Codable, Sendable { case queued, partial = "partially sent", sent, failed }

struct SendRecord: Codable, Sendable {
    let recipient: UUID
    let issuedAt: Int64
    var status: SendStatus
    var assetID: UUID?
}

enum Receipt: Hashable, Codable, Sendable {
    case delivery(sender: UUID, id: UUID)
    case message(sender: UUID, id: UUID)
    case group(id: UUID, sender: GroupParticipant, message: UUID)
}

extension LocalState {
    func policy(for peer: UUID) -> ChatPolicy {
        contacts[peer]?.policy ?? .initial
    }

    mutating func merge(_ candidate: ChatPolicy, for peer: UUID) {
        if candidate.supersedes(policy(for: peer)) { contacts[peer]?.policy = candidate }
    }

    // Record only authenticated events after checking the peer and deduplication receipts.
    mutating func record(_ content: ChatItem.Content, id: UUID, peer: UUID, issuedAt: Int64,
                         outgoing: Bool, policy: ChatPolicy?, temporaryExpiry: Date? = nil) {
        guard history[id] == nil else { return }
        if let policy {
            if !outgoing, policy.revision > 0 {
                recordNotice(policy, for: peer, issuedAt: issuedAt, control: content == .setting ? id : nil)
            }
            merge(policy, for: peer)
            if !outgoing, content == .setting { return }
        }
        history[id] = ChatItem(id: id, peer: peer, issuedAt: issuedAt, content: content, policy: policy,
                               temporaryExpiry: temporaryExpiry, status: outgoing ? .queued : nil,
                               directAuthor: outgoing ? account?.card.id : peer)
    }

    // An embedded policy may outlive its control on the relay. Use the earliest
    // known item until the control supplies its timestamp, retaining read state.
    private mutating func recordNotice(_ policy: ChatPolicy, for peer: UUID, issuedAt: Int64, control: UUID?) {
        if let notice = history.values.first(where: {
            $0.conversation == .direct(peer) && $0.content == .setting && $0.policy?.revision == policy.revision
                && $0.policy?.author == policy.author
        }) {
            guard notice.inferredNotice else { return }
            history[notice.id]?.issuedAt = control == nil ? min(issuedAt, notice.issuedAt) : issuedAt
            history[notice.id]?.inferredNotice = control == nil
            return
        }
        guard control != nil || policy.supersedes(self.policy(for: peer)) else { return }
        let id = control ?? UUID()
        history[id] = ChatItem(id: id, peer: peer, issuedAt: issuedAt, content: .setting, policy: policy,
                               temporaryExpiry: nil, status: nil, inferredNotice: control == nil,
                               directAuthor: policy.author)
    }

    mutating func recordPhoto(_ photo: StoredPhoto, outgoing: Bool) {
        guard photo.snap.groupID == nil, history[photo.id] == nil else { return }
        let snap = photo.snap
        attachmentIDs.insert(photo.id)
        if !outgoing || snap.retention == .saved { inbox.append(photo) }
        let expiry = Date(timeIntervalSince1970: Double(snap.expiresAt) / 1000)
        record(.photo(retention: snap.retention, seconds: snap.seconds), id: photo.id,
               peer: outgoing ? snap.recipientID : snap.senderID, issuedAt: snap.issuedAt,
               outgoing: outgoing, policy: snap.policy, temporaryExpiry: snap.retention == .saved ? nil : expiry)
    }

    // Record this only after authenticated admission. The receiver's short-lived
    // roster archive can expire before an unread or saved local copy does.
    func viewingGrant(for context: GroupMessageContext) -> UUID? {
        guard let group = groups[context.groupID], let contact = contacts[context.sender.id],
              context.owner.card == account?.card, context.sender.id != context.owner.id else { return nil }
        let current = group.active && context.matches(group.roster) && context.verified(by: contact, proofs: group.proofs)
        guard current || group.previous.contains(where: {
            context.matches($0.roster) && context.verified(by: contact, proofs: $0.proofs)
        }) else { return nil }
        return contact.suspensionGeneration
    }

    // A suspension rotates the sender generation. Commit a renewed grant with
    // the mutual check, even if nobody opens the thread before a departure.
    mutating func renewViewingGrants(after previous: LocalState) {
        guard !groups.isEmpty,
              groups.contains(where: { $0.value.proofs != previous.groups[$0.key]?.proofs }) ||
              contacts.contains(where: { $0.value.canSend && previous.contacts[$0.key]?.canSend != true })
        else { return }
        for item in history.values {
            guard let oldGrant = item.senderGeneration, let context = item.group,
                  let contact = contacts[context.sender.id], oldGrant != contact.suspensionGeneration,
                  let group = groups[context.groupID], group.active, context.matches(group.roster),
                  canView(item) else { continue }
            history[item.id]?.senderGeneration = contact.suspensionGeneration
        }
    }

    func canView(_ item: ChatItem) -> Bool {
        guard let context = item.group else { return canMessage(item.peer, in: item.conversation) }
        guard let me = try? enrolled().card, context.owner.card == me, item.peer == context.groupID,
              let group = groups[context.groupID], group.roster.id == context.groupID,
              group.roster.member(me.id)?.card == me,
              context.revision <= group.roster.revision || (!group.active && !item.outgoing),
              context.revision >= max(context.sender.startRevision, context.owner.startRevision) else { return false }
        if item.outgoing { return context.sender == context.owner }
        guard context.sender.id != me.id, let contact = contacts[context.sender.id],
              contact.card == context.sender.card, !contact.changed else { return false }
        if group.active, context.matches(group.roster) {
            return context.verified(by: contact, proofs: group.proofs)
        }
        // A removed phone may never see the admission revision in its roster.
        // Only this authenticated copy's persisted grant survives the archive.
        return item.senderGeneration == contact.suspensionGeneration
    }

    mutating func markSeen(_ id: UUID, at now: Date) {
        guard let item = history[id], item.isUnread, item.available(at: now), canView(item) else { return }
        history[id]?.seenAt = now
    }

    mutating func removePhoto(assetID: UUID) {
        inbox.removeAll { $0.assetID == assetID }
        if history[assetID]?.temporaryExpiry == nil { history.removeValue(forKey: assetID) }
        for (delivery, record) in statuses where record.assetID == assetID { statuses[delivery]?.assetID = nil }
        releaseIfUnused(assetID)
    }

    mutating func releaseIfUnused(_ id: UUID) {
        guard !inbox.contains(where: { $0.assetID == id }),
              !groupOutbox.values.contains(where: { $0.assetID == id }),
              !contacts.values.contains(where: { $0.outbox.contains { $0.attachmentID == id } })
        else { return }
        attachmentIDs.remove(id)
    }

    mutating func finish(_ item: Outgoing, peer: UUID, status: SendStatus) {
        contacts[peer]?.outbox.removeAll { $0.deliveryID == item.deliveryID }
        if let id = item.attachmentID { releaseIfUnused(id) }
        history[item.attachmentID ?? item.deliveryID]?.status = status
        statuses[item.deliveryID]?.status = status
        let completed = statuses.filter { $0.value.status != .queued }
        if completed.count > 100, let oldest = completed.min(by: { $0.value.issuedAt < $1.value.issuedAt }) {
            statuses.removeValue(forKey: oldest.key)
        }
    }
}

extension LocalState {
    // Share the receiver's deduplication index so a redelivery cannot restore a spent view.
    mutating func spend(_ photo: StoredPhoto, at now: Date = Date()) {
        let snap = photo.snap
        if snap.groupID == nil {
            let receipt = Receipt.message(sender: snap.senderID, id: snap.messageID)
            receipts[receipt] = max(receipts[receipt] ?? 0, snap.expiresAt)
        }
        if snap.retention != .saved { markSeen(photo.id, at: now) }
        removePhoto(assetID: photo.id)
    }

    mutating func sweepPhotos(at now: Date) -> Date? {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
        var next: Date?
        // The sender may remain offline throughout the entire delivery window.
        // Timer proposals need reconciliation even after the retry window ends.
        for send in groupOutbox.values where send.timer == nil {
            let end = send.deadline ?? send.batch.expiresAt
            if end <= milliseconds {
                finishGroupSend(send.batch.messageID, peer: nil, status: .failed)
            } else {
                let date = Date(timeIntervalSince1970: Double(end) / 1000)
                next = min(next ?? date, date)
            }
        }
        for item in history.values {
            guard let deadline = item.deadline else { continue }
            if deadline <= now {
                history.removeValue(forKey: item.id)
                if case .photo = item.content { removePhoto(assetID: item.id) }
            } else {
                next = min(next ?? deadline, deadline)
            }
        }
        for photo in inbox where photo.snap.retention != .saved && photo.snap.expiresAt <= milliseconds {
            removePhoto(assetID: photo.id)
        }
        receipts = receipts.filter { $0.value > milliseconds }
        let temporary = inbox.filter { $0.snap.retention != .saved }.map { $0.snap.expiresAt }
        if let first = (temporary + receipts.values).min() {
            let deadline = Date(timeIntervalSince1970: Double(first) / 1000)
            next = min(next ?? deadline, deadline)
        }
        return next
    }
}
