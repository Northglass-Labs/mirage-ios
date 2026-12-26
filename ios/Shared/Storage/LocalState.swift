import Foundation
import SignalKit

struct LocalState: Codable, Equatable, Sendable {
    var records = SignalRecords()
    var account: Account? {
        didSet {
            if account?.card != oldValue?.card || account?.credential != oldValue?.credential
                || account?.enrollmentPending == true {
                friendInvites = nil
                friendScanCursor = nil
                pendingFriendRequests = nil
                friendRequestName = nil
                friendWaits = nil
                friendDeliveries = nil
                pendingOpens = nil
                pendingEvents = nil
                heldEvents = nil
                pendingMarks = nil
                heldMarks = nil
                sentRecords = nil
                for asset in stories.keys { removeStory(asset, now: 0) }
                storyPeers = nil
                reactionChats = nil
                typedText = nil
                for id in videoInbox.keys { revokeDownload(id) }
                for (id, send) in videoOutbox {
                    if send.isSealed { videoOutbox[id]?.forgetKey() }
                    else { failVideo(id, now: 0, review: true) }
                }
                for id in contacts.keys where contacts[id]?.connectedByLink == true {
                    contacts[id]?.linkConsent = nil
                }
            }
        }
    }
    /// The user has read once what a copy in the camera roll means.
    var cameraRollExplained: Bool?
    var videoQuality: VideoQuality? // Saved by Build 6. Nothing reads it now.
    /// Where the relay is, for the notification extension. The app stores what it was built with.
    var relayAddress: URL?
    /// Nicknames that this phone gave people. Nobody else sees them.
    var friendNames: [UUID: String]?
    /// What the person calls themselves. It outlives an account, which gets a new ID.
    var username: Username?
    var usernames: [UUID: Username]?
    var friendInvites: [UUID: FriendInvite]?
    var friendScanCursor: UUID?
    var pendingFriendRequests: [UUID: PendingFriendRequest]?
    /// What a double tap adds. Nil until the owner has chosen one.
    var defaultReaction: String?
    var friendRequestName: String? // Before Build 10, the name in the last request. A start for the username.
    var friendWaits: [UUID: FriendWait]?
    private var friendDeliveries: [UUID: FriendDelivery]?
    var friendOutbox: [UUID: FriendDelivery] {
        get { friendDeliveries ?? [:] }
        set { friendDeliveries = newValue }
    }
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
    var pendingOpens: [UUID: PendingOpen]?
    var pendingEvents: [String: PendingEvent]?
    var heldEvents: [String: HeldEvent]?
    // Apart from the events, so that an earlier build can still open this vault.
    var pendingMarks: [String: PendingMarks]?
    var heldMarks: [HeldMark]?
    // By message ID, for media whose own copy here is gone.
    var sentRecords: [UUID: SentMedia]?
    var statuses: [UUID: SendRecord] = [:]
    // People removed as friends, until something connects them again.
    var removedFriends: Set<UUID>?
    // What the relay was last told about them: the groups in which they still notify.
    var silenced: [UUID: Set<UUID>]?
    // Strangers who wrote to this phone, each until the relay may notify about them again.
    var mutedStrangers: [UUID: Int64]?
    // Accounts known to accept capability version 2. A send still asks the relay.
    var build7Peers: Set<UUID>?
    // Friends known to have Stories. Posting still asks the relay.
    var storyPeers: Set<UUID>?
    // Per person, the chat of their last reaction to something this phone sent. The relay can't name it.
    var reactionChats: [UUID: String]?
    /// What was typed in each chat and not sent, by the chat's row key.
    var typedText: [String: String]?
    /// Only while the user is in Settings to allow saving it.
    var keptShot: KeptShot?
    // By their local asset IDs, your own and your friends'. History never has them.
    private var storyItems: [UUID: Story]?
    var stories: [UUID: Story] {
        get { storyItems ?? [:] }
        set { storyItems = newValue }
    }
    private var storyChoices: StorySettings?
    var storySettings: StorySettings {
        get { storyChoices ?? StorySettings() }
        set { storyChoices = newValue }
    }
    var receipts: [Receipt: Int64] = [:]
    var attachmentIDs: Set<UUID> = []

    // Local IDs are independent of the sender's attachment ID. No content keys here.
    private var committedVideos: [UUID: VideoManifest]?
    private var partialVideos: [UUID: VideoManifest]?
    private var videoCopies: [UUID: VideoDescriptor]?
    private var pendingVideos: [UUID: VideoSend]?
    private var incomingVideos: [UUID: VideoReceive]?
    // Outlive a discarded staging directory or retired outbox entry. Other
    // messages that Signal can't open are here too.
    private var rejectedVideos: [Receipt: RejectedVideo]?
    private var cancelledUploads: [UUID: VideoCancellation]?
    var videoRejections: [Receipt: RejectedVideo] {
        get { rejectedVideos ?? [:] }
        set { rejectedVideos = newValue }
    }
    var videoCancellations: [UUID: VideoCancellation] {
        get { cancelledUploads ?? [:] }
        set { cancelledUploads = newValue }
    }
    // Each key is a private asset ID. The viewer reads only these copies, and
    // a temporary outgoing send has none. Its content key stays in the outbox
    // until its packets are final, or until the send fails or expires.
    var videos: [UUID: VideoDescriptor] {
        get { videoCopies ?? [:] }
        set { videoCopies = newValue }
    }
    var videoOutbox: [UUID: VideoSend] {
        get { pendingVideos ?? [:] }
        set { pendingVideos = newValue }
    }
    var videoInbox: [UUID: VideoReceive] {
        get { incomingVideos ?? [:] }
        set { incomingVideos = newValue }
    }
    var videoAssets: [UUID: VideoManifest] {
        get { committedVideos ?? [:] }
        set { committedVideos = newValue }
    }
    var videoDownloads: [UUID: VideoManifest] {
        get { partialVideos ?? [:] }
        set { partialVideos = newValue }
    }
}

extension LocalState {
    /// Nil once it was sent or emptied. A chat that is gone keeps nothing, also if its last words come after its end.
    mutating func keepTyped(_ text: String?, in thread: ConversationID) {
        let exists = switch thread {
        case .direct(let peer): contacts[peer]?.isFriend == true
        case .group(let id): groups[id]?.active == true
        }
        var typed = typedText ?? [:]
        typed[thread.rowKey()] = exists ? text : nil
        typedText = typed.isEmpty ? nil : typed
    }
}

/// Where each stored property goes in the database. Here, because some of them are private.
extension LocalState {
    static let places: [StateRows.Place] = [
        // Before the rest: setting it clears what belongs to another account.
        .optional("account", \.account),
        .field("records", \.records),
        .optional("cameraRollExplained", \.cameraRollExplained),
        .optional("videoQuality", \.videoQuality),
        .optional("relayAddress", \.relayAddress),
        .optionalTable("friendNames", \.friendNames),
        .optional("username", \.username),
        .optionalTable("usernames", \.usernames),
        .optionalTable("friendInvites", \.friendInvites),
        .optional("friendScanCursor", \.friendScanCursor),
        .optionalTable("pendingFriendRequests", \.pendingFriendRequests),
        .optional("defaultReaction", \.defaultReaction),
        .optional("friendRequestName", \.friendRequestName),
        .optionalTable("friendWaits", \.friendWaits),
        .optionalTable("friendDeliveries", \.friendDeliveries),
        .table("contacts", \.contacts),
        .optionalTable("groupRecords", \.groupRecords),
        .optional("groupCapacity", \.groupCapacity),
        .optionalTable("pendingGroupChanges", \.pendingGroupChanges),
        .optionalTable("pendingGroupSends", \.pendingGroupSends),
        .field("inbox", \.inbox),
        .table("history", \.history),
        .optionalTable("pendingOpens", \.pendingOpens),
        .optionalTable("pendingEvents", \.pendingEvents),
        .optionalTable("heldEvents", \.heldEvents),
        .optionalTable("pendingMarks", \.pendingMarks),
        .optional("heldMarks", \.heldMarks),
        .optionalTable("sentRecords", \.sentRecords),
        .table("statuses", \.statuses),
        .optionalTable("removedFriends", \.removedFriends),
        .optionalTable("silenced", \.silenced),
        .optionalTable("mutedStrangers", \.mutedStrangers),
        .optionalTable("build7Peers", \.build7Peers),
        .optionalTable("storyPeers", \.storyPeers),
        .optionalTable("reactionChats", \.reactionChats),
        .optionalTable("typedText", \.typedText),
        .optional("keptShot", \.keptShot),
        .optionalTable("storyItems", \.storyItems),
        .optional("storyChoices", \.storyChoices),
        .table("receipts", \.receipts),
        .table("attachmentIDs", \.attachmentIDs),
        .optionalTable("committedVideos", \.committedVideos),
        .optionalTable("partialVideos", \.partialVideos),
        .optionalTable("videoCopies", \.videoCopies),
        .optionalTable("pendingVideos", \.pendingVideos),
        .optionalTable("incomingVideos", \.incomingVideos),
        .optionalTable("rejectedVideos", \.rejectedVideos),
        .optionalTable("cancelledUploads", \.cancelledUploads)
    ]
}

struct Card: Codable, Sendable, Hashable {
    let id: UUID
    let identityKey: Data
}

struct Account: Codable, Sendable, Equatable {
    let card: Card
    let credential: Data
    var enrollmentPending = false
    var pending: [PublicBundle]
    var generation = 0
}

extension Account {
    private enum LegacyKeys: CodingKey { case invite }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        card = try fields.decode(Card.self, forKey: .card)
        credential = try fields.decode(Data.self, forKey: .credential)
        pending = try fields.decode([PublicBundle].self, forKey: .pending)
        generation = try fields.decode(Int.self, forKey: .generation)

        // Build 2 kept a code only until enrollment succeeded. Unpublished
        // bundles can also belong to an already enrolled account.
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        enrollmentPending = try (legacy.contains(.invite) && !legacy.decodeNil(forKey: .invite))
            || fields.decodeIfPresent(Bool.self, forKey: .enrollmentPending) == true
    }
}

struct Outgoing: Codable, Sendable, Equatable {
    let deliveryID: UUID
    let expiresAt: Int64
    let packet: Packet
    let attachmentID: UUID?
    var isConfirmation = false
}

struct Contact: Codable, Equatable, Sendable {
    let card: Card
    var isFriend = false
    var changed = false
    // Every suspension rebuilds this contact, even if the original card returns.
    private(set) var suspensionGeneration = UUID()
    // These two checks are only for direct pairing.
    var localVerified = false
    var remoteVerified = false
    /// The owner of this phone compared safety numbers with this card, whether as a friend or in a group.
    var compared: Bool?
    /// They never confirmed a friendship that this phone had approved.
    var unconfirmed: Bool?
    var policy = ChatPolicy.initial
    var outbox: [Outgoing] = []
    /// How many packets went out past one that couldn't be sent. Nil once nothing is left to send.
    /// Signal keeps the keys for only five turns of a conversation, and a turn needs a packet each way.
    var overtaken: Int?
    static let overtakingLimit = 3
    mutating func countSent(overtaking: Bool) {
        if outbox.isEmpty { overtaken = nil } else if overtaking { overtaken = (overtaken ?? 0) + 1 }
    }
    /// Set when their inbox was full or the relay had an error. Everything queued for them waits.
    var retry: VideoRetry?
    func waitsToSend(at now: Int64) -> Bool { retry?.isOver(at: now) == false }
    var pendingPhotos: [Outgoing] { outbox.filter { $0.attachmentID != nil } }
    // Only the completed exchange sets this request ID. Neither direction of
    // the legacy manual comparison implies approval of an outstanding link.
    var linkConsent: UUID?
    // Set when they are removed as a friend. A direct friendship that can send takes precedence.
    var keptGroups: Set<UUID>?
    var connectedByLink: Bool { isFriend && !changed && linkConsent != nil }
    var comparedLocally: Bool { isFriend && !changed && localVerified }
    var canConfirm: Bool { comparedLocally }
    var canSend: Bool { connectedByLink || (canConfirm && remoteVerified) }
}

extension Contact {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        card = try values.decode(Card.self, forKey: .card)
        changed = try values.decode(Bool.self, forKey: .changed)
        suspensionGeneration = try values.decodeIfPresent(UUID.self, forKey: .suspensionGeneration) ?? UUID()
        localVerified = try values.decode(Bool.self, forKey: .localVerified)
        remoteVerified = try values.decode(Bool.self, forKey: .remoteVerified)
        compared = try values.decodeIfPresent(Bool.self, forKey: .compared)
        unconfirmed = try values.decodeIfPresent(Bool.self, forKey: .unconfirmed)
        linkConsent = try values.decodeIfPresent(UUID.self, forKey: .linkConsent)
        keptGroups = try values.decodeIfPresent(Set<UUID>.self, forKey: .keptGroups)
        policy = try values.decode(ChatPolicy.self, forKey: .policy)
        outbox = try values.decode([Outgoing].self, forKey: .outbox)
        overtaken = try values.decodeIfPresent(Int.self, forKey: .overtaken)
        retry = try values.decodeIfPresent(VideoRetry.self, forKey: .retry)
        // Preserve verified friends and access to blocked copies in DM-only vaults.
        isFriend = try values.decodeIfPresent(Bool.self, forKey: .isFriend) ?? (localVerified || changed)
    }
}

struct StoredPhoto: Codable, Equatable, Sendable, Identifiable {
    let snap: Snap
    let assetID: UUID
    var id: UUID { assetID }
}

/// How the shot in review is sent, as far as that is chosen.
struct ShotOptions: Codable, Equatable, Sendable {
    /// How long it can be viewed. Nil for no limit.
    var seconds: Int? = 10
    /// Who is marked in Send To.
    var recipient: ConversationID?
    /// Whether that is My Story. Nil until somebody is marked there.
    var story: Bool?
    /// The chat timer that was shown with them.
    var approvedTimer: ChatPolicy?
}

/// The photo or video in review, during the trip to Settings that allows saving it. iOS can end Mirage for that change.
/// The picture is sealed like everything else that is stored, and this has its key.
struct KeptShot: Codable, Equatable, Sendable {
    enum Media: Codable, Equatable, Sendable {
        case photo(digest: Data)
        case video(Clip)
    }
    struct Clip: Codable, Equatable, Sendable {
        let quality: VideoQuality
        let durationMS: Int
        let hasAudio: Bool
        let picture: CGSize
        let playback: VideoPlayback
        let muted: Bool
        let soundLost: Bool
    }
    let assetID: UUID
    let key: Data
    let media: Media
    /// In milliseconds. It counts for `Session.keptShotLife` from then on.
    let storedAt: Int64
    var caption: SnapCaption?
    /// The bytes of the drawing. On a photo they can be more than a `SnapDrawing` takes when it is decoded, and one value
    /// that can't be decoded would keep the whole store from opening.
    var drawing: Data?
    /// The same lines for PencilKit, so that more can be drawn or taken back.
    var ink: Data?
    var options = ShotOptions()
    /// The chat that it answers. Nil if it was taken on the camera page.
    var replyTo: ConversationID?
    /// The camera was opened to add to My Story.
    var postsStory = false
    /// The group that it is for, as it was reviewed.
    var audience: GroupAudience?
}

enum SendStatus: String, Codable, Sendable { case queued, partial = "partially sent", sent, failed }

struct SendRecord: Codable, Equatable, Sendable {
    let recipient: UUID
    let issuedAt: Int64
    var status: SendStatus
    var assetID: UUID?
}

enum Receipt: Hashable, Codable, Sendable {
    case delivery(sender: UUID, id: UUID)
    case friendRequest(id: UUID)
    case friendLink(issuer: UUID, digest: Data)
    case message(sender: UUID, id: UUID)
    case group(id: UUID, sender: GroupParticipant, message: UUID)
    // This person has told us that they saved this photo or video.
    case save(sender: UUID, message: UUID)
    // They have had their answer for this hour.
    case saveAnswer(to: UUID)
}

extension LocalState {
    func policy(for peer: UUID) -> ChatPolicy {
        contacts[peer]?.policy ?? .initial
    }

    mutating func merge(_ candidate: ChatPolicy, for peer: UUID) {
        let known = policy(for: peer)
        if candidate.supersedes(known), !candidate.isTooFarAhead(of: known) { contacts[peer]?.policy = candidate }
    }

    // Record only authenticated events after checking the peer and deduplication receipts.
    mutating func record(_ content: ChatItem.Content, id: UUID, peer: UUID, issuedAt: Int64,
                         outgoing: Bool, policy: ChatPolicy?, temporaryExpiry: Date? = nil, message: UUID? = nil,
                         reply: ItemReference? = nil, story: Bool = false) {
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
        if let message, content != .setting {
            history[id]?.directMessage = message
            history[id]?.directGeneration = contacts[peer]?.suspensionGeneration
            history[id]?.reply = reply
            if story, reply != nil { history[id]?.answersStory = true }
        }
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
        let known = self.policy(for: peer)
        guard control != nil || policy.supersedes(known), !policy.isTooFarAhead(of: known) else { return }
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
               outgoing: outgoing, policy: snap.policy, temporaryExpiry: snap.retention == .saved ? nil : expiry,
               message: snap.messageID)
        if let token = snap.openToken {
            if outgoing, let contact = contacts[snap.recipientID] {
                history[photo.id]?.openTargets = [snap.recipientID: OpenTarget(token: token,
                    generation: contact.suspensionGeneration, period: nil)]
            } else if !outgoing {
                rememberOpenToken(token, for: photo.id, from: snap.senderID)
            }
        }
    }

    // Record this only after authenticated admission. The receiver's short-lived
    // roster archive can expire before an unread or saved local copy does.
    func viewingGrant(for context: GroupMessageContext) -> UUID? {
        guard let group = groups[context.groupID], let contact = contacts[context.sender.id],
              context.owner.card == account?.card, context.sender.id != context.owner.id else { return nil }
        let current = group.active && context.matches(group.roster)
        guard context.matches(contact), current || group.previous.contains(where: { context.matches($0.roster) })
        else { return nil }
        return contact.suspensionGeneration
    }

    // A suspension rotates the sender generation. Commit a renewed grant with
    // the check that ends it, even if nobody opens the thread before a departure.
    mutating func renewViewingGrants(after previous: LocalState) {
        guard !groups.isEmpty,
              contacts.contains(where: { !$0.value.changed && previous.contacts[$0.key]?.changed == true })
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
        if group.active, context.matches(group.roster) { return true }
        // A removed phone may never see the admission revision in its roster.
        // Only this authenticated copy's persisted grant survives the archive.
        return item.senderGeneration == contact.suspensionGeneration
    }

    mutating func markSeen(_ id: UUID, at now: Date) {
        guard let item = history[id], item.isUnread, item.available(at: now), canView(item) else { return }
        history[id]?.seenAt = now
        noteRead(item, now: Int64(now.timeIntervalSince1970 * 1000))
    }

    mutating func removePhoto(assetID: UUID) {
        inbox.removeAll { $0.assetID == assetID }
        if let item = history[assetID], item.temporaryExpiry == nil {
            rememberSent(item, now: Int64(Date().timeIntervalSince1970 * 1000))
            history.removeValue(forKey: assetID)
            pendingOpens?[assetID] = nil
        }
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
        trimStatuses()
    }

    mutating func trimStatuses() {
        let completed = statuses.filter { $0.value.status != .queued }
        if completed.count > 100, let oldest = completed.min(by: { $0.value.issuedAt < $1.value.issuedAt }) {
            statuses.removeValue(forKey: oldest.key)
        }
    }
}

extension LocalState {
    // Only an unread received marker can spend a temporary key. Keep both
    // delivery and logical receipts intact when retiring its persistent copy.
    mutating func consumeVideo(_ id: UUID, in thread: ConversationID, now: Date) throws -> (VideoDescriptor, ChatItem) {
        guard let descriptor = video(for: id, in: thread, now: now), let item = history[id],
              item.issuedAt == descriptor.issuedAt, item.policy == descriptor.policy,
              item.content == .video(retention: descriptor.retention, playback: descriptor.playback,
                                     durationMS: descriptor.durationMS) else { throw ViewingFailure.unavailable }
        let me = try enrolled().card
        if let context = item.group {
            // The sender keeps the first recipient's sealed descriptor. Its
            // viewing permission comes from the author's own history context.
            guard let copy = descriptor.context, copy.groupID == context.groupID,
                  copy.revision == context.revision, copy.messageID == context.messageID,
                  copy.sender == context.sender, context.owner.card == me,
                  item.outgoing || copy.owner == context.owner else { throw ViewingFailure.unavailable }
        } else {
            guard descriptor.context == nil, let peer = contacts[item.peer]?.card,
                  descriptor.sender == (item.outgoing ? me : peer),
                  descriptor.recipient == (item.outgoing ? peer : me) else { throw ViewingFailure.unavailable }
        }
        // Check the authenticated format at issuance. A saved copy's local
        // timer is independent of the original relay window.
        try descriptor.validate(sender: descriptor.sender, recipient: descriptor.recipient,
                                context: descriptor.context, now: descriptor.issuedAt)
        if descriptor.retention != .saved {
            guard item.isUnread, let expiry = item.temporaryExpiry,
                  expiry <= Date(timeIntervalSince1970: Double(descriptor.expiresAt) / 1000)
            else { throw ViewingFailure.unavailable }
            removeVideo(assetID: id)
        }
        markSeen(id, at: now)
        guard let updated = history[id], !updated.isUnread else { throw ViewingFailure.unavailable }
        return (descriptor, updated)
    }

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

    mutating func pruneFriendLinks(now: Int64) {
        pruneFriendControls(now: now)
        let owner = try? enrolled().card
        // A clock correction can temporarily put issuance in the future. Recheck the
        // entire window at use, but don't revoke a live invitation on that basis.
        friendInvites = friendInvites?.filter { _, invite in
            invite.issuer == owner && invite.expiresAt > now
        }
        pendingFriendRequests = pendingFriendRequests?.filter { _, request in
            guard request.expiresAt > now else { return false }
            guard let id = request.inviteID else { return request.requester == owner }
            guard let invite = friendInvites?[id] else { return false }
            return FriendBinding(request).matches(invite)
        }
        if !hasOpenFriendInvite(now: now) { friendScanCursor = nil }
    }

    mutating func sweepPhotos(at now: Date) -> Date? {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
        pruneFriendLinks(now: milliseconds)
        var next = sweepVideoTransfers(at: milliseconds)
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
                rememberSent(item, now: milliseconds)
                history.removeValue(forKey: item.id)
                if case .photo = item.content { removePhoto(assetID: item.id) }
                if case .video = item.content { removeVideo(assetID: item.id) }
            } else {
                next = min(next ?? deadline, deadline)
            }
        }
        for photo in inbox where photo.snap.retention != .saved && photo.snap.expiresAt <= milliseconds {
            removePhoto(assetID: photo.id)
        }
        if let end = sweepStories(now: milliseconds) {
            let deadline = Date(timeIntervalSince1970: Double(end) / 1000)
            next = min(next ?? deadline, deadline)
        }
        pruneOpens(now: milliseconds)
        pruneEvents(now: milliseconds)
        pruneMarks(now: milliseconds)
        pruneSentMedia(now: milliseconds)
        receipts = receipts.filter { $0.value > milliseconds }
        let temporary = inbox.filter { $0.snap.retention != .saved }.map { $0.snap.expiresAt }
        let invites = friendInvites?.values.map(\.expiresAt) ?? []
        let requests = pendingFriendRequests?.values.map(\.expiresAt) ?? []
        let controls = friendOutbox.values.map(\.expiresAt) + (friendWaits?.values.map(\.expiresAt) ?? [])
        let opens = pendingOpens?.values.map(\.expiresAt) ?? []
        let events = (pendingEvents?.values.map { min($0.expiresAt, $0.renewUntil ?? $0.expiresAt) } ?? [])
            + (heldEvents?.values.map(\.event.expiresAt) ?? [])
        if let first = (temporary + receipts.values + invites + requests + controls + opens + events).min() {
            let deadline = Date(timeIntervalSince1970: Double(first) / 1000)
            next = min(next ?? deadline, deadline)
        }
        return next
    }
}

extension LocalState {
    /// When the next thing on a screen ends by a timer. What else expires can wait for whatever is stored next.
    func nextEnd(after now: Date) -> Date? {
        let requests = (friendInvites ?? [:]).values.map(\.expiresAt) + (pendingFriendRequests ?? [:]).values.map(\.expiresAt)
            + (friendWaits ?? [:]).values.map(\.expiresAt) + friendOutbox.values.map(\.expiresAt)
            + (pendingEvents ?? [:]).values.compactMap { if case .friendOffer = $0.kind { $0.expiresAt } else { nil } }
        // They fail then.
        let sends = groupOutbox.values.filter { $0.timer == nil }.map { $0.deadline ?? $0.batch.expiresAt }
            + videoOutbox.values.map(\.deadline)
        let dates = (requests + sends).map { Date(timeIntervalSince1970: Double($0) / 1000) }
            + history.values.compactMap(\.deadline) + stories.values.map(\.ends)
            // A group says for a day who joined or left.
            + groups.values.compactMap { $0.previous.last?.expiresAt }
        return dates.filter { $0 > now }.min()
    }
}
