import PhotosUI
import SwiftUI

struct Friend: Identifiable, Sendable {
    let card: Card
    let name: String
    let username: String?
    let localName: String?
    let groupName: String
    let changed: Bool
    let canSend: Bool
    let connectedByLink: Bool
    let verified: Bool
    let waiting: Bool
    /// They never confirmed that this phone approved them.
    let unconfirmed: Bool
    /// They have compared safety numbers with this phone's current card.
    let comparedByThem: Bool
    let policy: ChatPolicy
    var id: UUID { card.id }

    var state: String {
        if changed { return "Safety number changed" }
        if canSend { return "Connected" }
        if unconfirmed { return "Hasn’t connected" }
        return waiting ? "Has to verify you" : "Not verified yet"
    }
}

struct Inbox: Sendable {
    struct BlockedCopy: Identifiable, Sendable {
        let id: UUID
        let sent: Date
    }

    let blockedCopies: [UUID: [BlockedCopy]]
    private let blockedGroupCopies: [UUID: [BlockedCopy]]
    let activity: [UUID: ChatActivity]
    let groupActivity: [UUID: ChatActivity]
    let card: Card?
    let username: String?
    let defaultReaction: String
    /// The name from their last friend request, before Mirage had usernames.
    let suggestedUsername: String
    let enrollmentPending: Bool
    let requests: FriendRequests
    let friends: [Friend]
    let groups: [GroupSummary]
    /// People in active groups, for notifications.
    let memberNames: [UUID: String]
    private let groupsByPerson: [UUID: Set<UUID>]
    let groupCapacity: Int?
    let creatingGroups: [String]

    init(_ state: LocalState, now: Date = .now) {
        enrollmentPending = state.account?.enrollmentPending == true
        card = try? state.enrolled().card
        username = state.username?.name
        defaultReaction = state.defaultReaction ?? Emoji.defaults[0]
        suggestedUsername = state.friendRequestName ?? ""
        requests = FriendRequests(state)
        var visible: [ConversationID: [ChatItem]] = [:]
        var blocked: [ConversationID: [BlockedCopy]] = [:]
        for item in state.history.values {
            if state.canView(item) {
                visible[item.conversation, default: []].append(item)
            } else {
                switch item.content {
                case .text, .photo(.saved, _), .video(.saved, _, _):
                    blocked[item.conversation, default: []].append(BlockedCopy(id: item.id, sent: item.sent))
                case .setting, .savedNotice, .photo, .video: break
                }
            }
        }
        var activity: [UUID: ChatActivity] = [:], groupActivity: [UUID: ChatActivity] = [:]
        for (thread, items) in visible {
            switch thread {
            case .direct(let peer): activity[peer] = ChatActivity(items)
            case .group(let id): groupActivity[id] = ChatActivity(items)
            }
        }
        self.activity = activity
        self.groupActivity = groupActivity
        self.groups = state.groups.values.compactMap {
            GroupSummary($0, state: state, activity: groupActivity[$0.roster.id],
                         now: Int64(now.timeIntervalSince1970 * 1000))
        }
        var shared: [UUID: Set<UUID>] = [:]
        for group in state.groups.values where group.active {
            for member in group.roster.members { shared[member.id, default: []].insert(group.roster.id) }
        }
        groupsByPerson = shared
        groupCapacity = state.groupCapacity
        creatingGroups = (state.pendingGroupChanges ?? [:]).values.compactMap {
            $0.request.operation == .create ? $0.introduction?.title : nil
        }.sorted()
        let groupNames = state.groupDisplayNames()
        let members = Set(state.groups.values.filter(\.active).flatMap { $0.roster.members.map(\.id) })
        memberNames = groupNames.filter { members.contains($0.key) }
        let directNames = state.groupDisplayNames(friendsOnly: true)
        friends = state.contacts.values.filter(\.isFriend).map {
            Friend(card: $0.card, name: directNames[$0.card.id] ?? "Friend",
                   username: state.usernames?[$0.card.id]?.name, localName: state.friendNames?[$0.card.id], groupName: groupNames[$0.card.id] ?? "Member",
                   changed: $0.changed, canSend: $0.canSend, connectedByLink: $0.connectedByLink,
                   verified: $0.canSend && state.compared(with: $0.card.id),
                   waiting: $0.comparedLocally && !$0.canSend, unconfirmed: $0.unconfirmed == true,
                   comparedByThem: state.compared(by: $0.card.id),
                   policy: $0.canSend ? $0.policy : .initial)
        }.sorted {
            let left = activity[$0.id]?.sent ?? .distantPast
            let right = activity[$1.id]?.sent ?? .distantPast
            if left != right { return left > right }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var direct: [UUID: [BlockedCopy]] = [:], groups: [UUID: [BlockedCopy]] = [:]
        for (thread, copies) in blocked {
            let sorted = copies.sorted { $0.sent > $1.sent }
            switch thread {
            case .direct(let peer): direct[peer] = sorted
            case .group(let id): groups[id] = sorted
            }
        }
        blockedCopies = direct
        blockedGroupCopies = groups
    }

    func groups(with person: UUID) -> [GroupSummary] {
        let ids = groupsByPerson[person] ?? []
        return groups.filter { ids.contains($0.id) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func blockedCopies(for thread: ConversationID) -> [BlockedCopy] {
        switch thread {
        case .direct(let peer): blockedCopies[peer] ?? []
        case .group(let id): blockedGroupCopies[id] ?? []
        }
    }
}

enum Screen: Hashable {
    case inPerson, reviewLink, settings, storyAudience
    case add, conversation(ConversationID), profile(UUID), capture(ConversationID)
    case newGroup, addMembers(UUID), groupDetails(UUID), member(group: UUID, peer: UUID)

    static func conversation(_ peer: UUID) -> Self { .conversation(.direct(peer)) }

    static func capture(_ peer: UUID) -> Self { .capture(.direct(peer)) }

    var groupID: UUID? {
        switch self {
        case .conversation(.group(let id)), .capture(.group(let id)), .addMembers(let id),
             .groupDetails(let id), .member(let id, _): id
        default: nil
        }
    }
}

@MainActor @Observable
final class Session {
    let pairing: Pairing
    let exchange: Exchange
    let groups: GroupService
    let viewer: Viewer
    let zoom = SnapZoom()
    let stories: StoryPlayer
    private(set) var shelf = StoryShelf(LocalState(), now: .now)
    /// Where the open story came from.
    var storyOrigin: StoryOrigin?
    /// The camera was opened to add to My Story, which lasts until it is left.
    var postsStory = false
    let camera: Camera
    /// Photos chosen from the library for the open chat.
    let library = LibraryTray()
    /// Copies for the camera roll.
    let saves = Saves()
    var page = HomePage.camera {
        didSet {
            if page != .camera && oldValue == .camera {
                postsStory = false
                camera.stop()
                captureID = nil
                discardKeptClip()
                if videoReview != nil { review = nil }
            }
        }
    }
    var path: [Screen] = [] {
        didSet {
            if path != oldValue {
                if oldValue.last == .reviewLink {
                    pendingFriendLink = nil
                    retryEvent = nil
                }
                if let draft = messageDraft, !staysIn(draft.thread, reviewed: draft.review) { messageDraft = nil }
                library.picking = false
                if let owner = libraryOwner, !staysIn(owner.thread, reviewed: owner.review) { clearLibrary() }
                photoReview = nil
                captureAccess = nil
                threadAccess = nil
                sequence = nil
                awaited = nil
                // Replays from Chats wait for their chat. They end once it was open, or another one opens.
                if case .conversation = oldValue.last { viewer.leaveConversation() }
                else { viewer.leaveConversation(keepingReplays: true) }
                if case .conversation(let thread) = path.last { viewer.dropReplays(outside: thread) }
                camera.stop()
                captureID = nil
                discardKeptClip()
                review = nil
                destinations = destinations.filter { $0.key == path.last?.groupID }
                // Whatever refresh was running is thrown away, and with it the news for Chats, so another
                // follows every change of the screen, also back to Chats.
                if active { Task { await refresh() } }
            }
        }
    }
    /// What waits in the composer survives the camera reply, and in a group its details and checks.
    private func staysIn(_ thread: ConversationID, reviewed: GroupDestination?) -> Bool {
        guard path.first == .conversation(thread) else { return false }
        return reviewed.map { path.last?.groupID == $0.id } == true
            || path == [.conversation(thread)] || path == [.conversation(thread), .capture(thread)]
    }
    enum CaptureDraft {
        case photo(Draft)
        case video(VideoReview)
    }
    var captureID: UUID? {
        didSet {
            if captureID == nil {
                recordingLocked = false
                camera.onVideoLimit = nil
                camera.onMicrophoneTaken = nil
                camera.onVideoStatus = nil
                camera.onVideoInterruption = nil
            }
        }
    }
    /// The tabs are hidden meanwhile, so that a stray tap can't leave the camera and lose the clip.
    /// Lasts until the clip is written, then ends with the capture, however that happens.
    private(set) var recordingLocked = false
    func lockRecording() { recordingLocked = captureID != nil }
    var cameraIdle: Bool { captureID == nil && preparingPhoto != camera.generation && review == nil && kept == nil }

    /// The clip of a recording that the user did not end: the app became inactive, or something took the
    /// microphone or the touch, often just before that. It waits out of sight, with the recipients it was
    /// recorded for, and opens in review once it is written and the app has stayed active.
    final class KeptClip {
        fileprivate let target: GroupDestination?
        fileprivate let access: ViewingAccess?
        fileprivate let writing: Task<VideoDraft, Error>
        fileprivate let soundLost: Bool
        fileprivate(set) var result: Result<VideoDraft, Error>?
        fileprivate(set) var settled = false
        fileprivate var settling: Task<Void, Never>? {
            didSet { oldValue?.cancel() }
        }

        fileprivate init(target: GroupDestination?, access: ViewingAccess?, writing: Task<VideoDraft, Error>, soundLost: Bool) {
            self.target = target
            self.access = access
            self.writing = writing
            self.soundLost = soundLost
        }
    }
    private(set) var kept: KeptClip?
    /// Changes even if a clip is kept and discarded at once, so that the camera screen notices.
    private(set) var clipsKept = 0
    /// How long the app has to stay active before a kept clip opens.
    @ObservationIgnored var settleTime = Duration.milliseconds(300)
    private(set) var review: CaptureDraft? {
        didSet {
            if case .video(let video) = oldValue {
                video.discard()
                saves.reviewedVideoEnded()
            }
            captionDraft = CaptionDraft()
            drawingDraft = DrawingDraft()
            if review != nil { camera.stop() }
            if path.isEmpty, review == nil {
                photoReview = nil
                destinations = [:]
            }
        }
    }
    var draft: Draft? {
        get { if case .photo(let draft) = review { return draft }; return nil }
        set { review = newValue.map(CaptureDraft.photo) }
    }
    var videoReview: VideoReview? {
        if case .video(let video) = review { return video }
        return nil
    }
    func discardReview() { review = nil }
    /// The text on the photo or video in review. It waits and goes with it.
    var captionDraft = CaptionDraft()
    var drawingDraft = DrawingDraft()
    var reviewMarks: SnapMarks { SnapMarks(drawing: drawingDraft.drawing, caption: captionDraft.caption) }
    var videoMetadata: VideoMetadata? {
        var metadata = videoReview?.draft.metadata
        metadata?.caption = captionDraft.caption
        metadata?.drawing = drawingDraft.drawing
        return metadata
    }

    /// The photo in review as it is sent. Throws if it is gone, or waits for a return, once it is drawn.
    func withMarks(_ photo: SealedPhoto) async throws -> SealedPhoto {
        let marks = reviewMarks
        guard !marks.isEmpty else { return photo }
        let marked = try await Task.detached { try PhotoCodec.adding(marks, to: photo) }.value
        guard active, draft?.photo.digest == photo.digest else { throw CancellationError() }
        return marked
    }

    private var uploads: [UUID: UploadState] = [:]
    private var uploaded: [UUID: Double] = [:]
    func noteUpload(_ id: UUID, _ fraction: Double) {
        // Redraw only for a new number.
        let old = uploaded[id] ?? 0
        if Int(fraction * 100) > Int(old * 100) { uploaded[id] = fraction }
    }

    func videoProgress(for item: ChatItem) -> String? {
        guard isViewing(item.conversation), item.outgoing, case .video = item.content else { return nil }
        return uploads[item.id]?.text(live: uploaded[item.id])
    }
    var inbox = Inbox(LocalState())
    private var destinations: [UUID: GroupDestination] = [:]
    private var frozenPhotoReview: GroupDestination?
    var photoReview: GroupDestination? {
        get {
            guard let review = frozenPhotoReview, destination(for: review.id) != nil else { return nil }
            return review
        }
        set {
            frozenPhotoReview = newValue
            videoReview?.bind(newValue?.access)
        }
    }

    /// The access that ends the review with it, if it has recipients already.
    var reviewAccess: ViewingAccess? { photoReview?.access ?? captureAccess }

    var canReviewPhoto: Bool {
        guard active, review != nil else { return false }
        if case .capture(.group(let id)) = path.last { return photoReview?.id == id }
        return frozenPhotoReview == nil || photoReview != nil
    }

    var creatingGroup = false
    var active = false
    var loaded = false
    var offline = false
    var alert: String?
    /// A send that failed after the app became inactive. It is shown on return.
    @ObservationIgnored private var missedAlert: String?
    /// Once is enough until the next launch.
    @ObservationIgnored private var namedClock = false
    /// Becomes that alert if the photo in review goes before the return.
    @ObservationIgnored private var alertIfLost: String?
    private var poll: Task<Void, Never>?
    private var listening: Task<Void, Never>?
    /// The relay says when something is waiting, so asking can wait longer.
    private(set) var live = false
    /// Only the real app notifies.
    @ObservationIgnored var alerts: Alerts?
    private(set) var syncing: Task<Void, Never>?
    private var needsSync = false
    /// How many syncs have begun.
    @ObservationIgnored private var syncs = 0
    /// The chat that a notification opened, and the syncs until then. They may have missed what it was about.
    private var awaited: (thread: ConversationID, syncs: Int)?
    /// When something that the relay refused may be sent again.
    @ObservationIgnored private var resend: Date?
    @ObservationIgnored private var reactionSync: Task<Void, Never>?
    @ObservationIgnored private var reviewSettling: Task<Void, Never>?
    /// Quick changes of mind become one delivery.
    @ObservationIgnored var reactionDelay = Duration.seconds(1)
    let wall: () -> Date
    private var threadAccess: ViewingAccess?
    private var captureAccess: ViewingAccess?
    struct MessageDraft {
        let thread: ConversationID
        let access: ViewingAccess
        var review: GroupDestination?
        var text: String
        var reply: ItemReference?
        var submission: UUID?
    }
    private(set) var messageDraft: MessageDraft?
    /// The chat, its access and the recipients the library photos were chosen for.
    private struct LibraryOwner {
        let thread: ConversationID
        let access: ViewingAccess
        var review: GroupDestination?
    }
    private var libraryOwner: LibraryOwner?
    var submissions = 0
    private var preparingPhoto: UUID?

    // Keep both the launch event and the parsed link out of navigation
    // values, scene restoration and the vault.
    private struct LinkEvent {
        let id = UUID()
        let url: URL?
    }
    private var linkEvent: LinkEvent? {
        didSet {
            guard let linkEvent else { return }
            // Invalidate the old Add synchronously, even while locked or
            // waiting for the new preview to finish in the vault.
            pendingFriendLink = nil
            retryEvent = nil
            if friendReviewID != linkEvent.id {
                replacingFriendLink = path.last == .reviewLink
                friendReviewID = linkEvent.id
            }
        }
    }
    private var retryEvent: LinkEvent?
    private(set) var pendingFriendLink: FriendLink?
    private(set) var friendReviewID = UUID()
    private(set) var replacingFriendLink = false
    var previewingFriendLink: Bool { linkEvent != nil }
    var canRetryPreview: Bool { retryEvent != nil }

    func retryPreview() {
        guard let retryEvent, active, path.last == .reviewLink else { return }
        linkEvent = retryEvent
    }

    var friendTime: Int64 { Int64(wall().timeIntervalSince1970 * 1000) }

    func openFriendLink(_ url: URL) {
        linkEvent = LinkEvent(url: url.absoluteString.utf8.count <= 1024 ? url : nil)
    }

    func pasteFriendLink(_ text: String) {
        // Copying a whole line often takes its end along.
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = text.utf8.count <= 1024 ? URL(string: text, encodingInvalidCharacters: false) : nil
        linkEvent = LinkEvent(url: url?.absoluteString == text ? url : nil)
    }

    var readyFriendLinkID: UUID? {
        guard let linkEvent, loaded, active, alert == nil, inbox.card == nil || inbox.username != nil,
              submissions == 0, !saves.busy, saves.question == nil,
              cameraIdle, messageDraft == nil, !library.hasPhotos, !library.picking,
              !viewer.isOpening, !viewer.isPresenting, sequence == nil, !stories.isOpen,
              // Leaving Chats for the link keeps its replays. Leaving a chat does not.
              activeThread == nil || viewer.replayIDs.isEmpty else { return nil }
        if path.isEmpty || path == [.add] || path.last == .reviewLink { return linkEvent.id }
        if case .conversation = path.last { return linkEvent.id }
        return nil
    }

    func reviewFriendLink() async {
        guard let event = linkEvent, readyFriendLinkID == event.id else { return }
        guard let owner = inbox.card else {
            linkEvent = nil
            alert = "Finish setup, then reopen your friend’s link."
            return
        }
        var link: FriendLink?
        var retry = false
        if let url = event.url {
            do { link = try await pairing.previewLink(url, now: friendTime) }
            catch is Pairing.Failure { }
            catch is Relay.Failure { }
            catch { retry = true }
        }
        guard !Task.isCancelled, readyFriendLinkID == event.id, inbox.card == owner else { return }
        linkEvent = nil
        pendingFriendLink = link
        if retry { retryEvent = event }
        guard path.last != .reviewLink else { return }
        pageBeforeLink = page
        page = .chats
        path.append(.reviewLink)
    }

    @ObservationIgnored private var pageBeforeLink: HomePage?

    /// Back to where the link was opened.
    func closeFriendLink() {
        guard path.last == .reviewLink else { return }
        path.removeLast()
        if path.isEmpty, let pageBeforeLink { page = pageBeforeLink }
    }

    func setUsername(_ name: String) async {
        do { try await pairing.setUsername(name) }
        catch { alert = "Couldn’t save your username. Check storage and try again." }
        await refresh()
        sync()
    }

    func setDefaultReaction(_ emoji: String) async {
        do { try await pairing.vault.transaction { try $0.setDefaultReaction(emoji) } }
        catch { alert = "Couldn’t save this reaction. Check storage and try again." }
        await refresh()
    }

    init(vault: Vault, relay: Relay, camera: Camera, wall: @escaping () -> Date = Date.init,
         videoTime: Duration = .seconds(20)) {
        self.camera = camera
        camera.useVideoStorage(in: vault)
        self.wall = wall
        pairing = Pairing(vault: vault, relay: relay)
        groups = GroupService(vault: vault, relay: relay)
        exchange = Exchange(vault: vault, relay: relay, videoTime: videoTime)
        viewer = Viewer(vault: vault, wall: wall, monotonic: { .now })
        stories = StoryPlayer(exchange: exchange, vault: vault, wall: wall)
        stories.noted = { [weak self] in
            self?.syncSoon()
            Task { await self?.refresh() }
        }
        viewer.refreshSession = { [weak self] in await self?.refresh() }
        viewer.receiptSaved = { [weak self] in self?.syncSoon() }
        viewer.closing = { [weak self] in self?.returnPicture($0) }
        viewer.ended = { [weak self] in self?.snapEnded($0, visible: $1) }
    }

    static func make() async throws -> Session {
        #if DEBUG
        if let scenario = SyntheticScenario.requested {
            return try await scenario.session()
        }
        #endif
        var configured = Bundle.main.object(forInfoDictionaryKey: "MirageRelayURL") as? String ?? ""
        #if DEBUG && targetEnvironment(simulator)
        if configured.isEmpty { configured = "http://127.0.0.1:8787" }
        #endif
        let relay: Relay
        if let url = URL(string: configured), !configured.isEmpty {
            relay = try Relay(base: url)
        } else {
            relay = try Relay(base: URL(string: "https://unconfigured.invalid")!) { _ in
                throw Relay.Failure.invalidEndpoint
            }
        }
        let session = try Session(vault: Vault(), relay: relay, camera: Camera())
        session.alerts = .shared
        return session
    }

    func friend(_ id: UUID) -> Friend? { inbox.friends.first { $0.id == id } }

    func removeFriend(_ card: Card) {
        guard active, friend(card.id)?.card == card else { return }
        // Leaving first closes anything open from the chat.
        path = []
        Task {
            do { try await pairing.removeFriend(card) }
            catch { alert = "Couldn’t remove this friend. Try again." }
            await refresh()
            sync()
        }
    }

    func details(for id: UUID) -> GroupDetails? {
        guard path.last?.groupID == id else { return nil }
        return destination(for: id)?.details
    }

    func destination(for id: UUID) -> GroupDestination? {
        guard active, let destination = destinations[id], destination.access.isValid else { return nil }
        return destination
    }

    func capture(for peer: UUID) { capture(for: .direct(peer)) }

    func capture(for thread: ConversationID) {
        guard active else { return }
        switch thread {
        case .direct(let peer):
            guard friend(peer)?.canSend == true else { return }
            let grant = isViewing(thread) ? threadAccess : nil
            path.append(.capture(thread))
            captureAccess = grant
        case .group(let id):
            guard isViewing(thread), let target = destination(for: id), target.canSend else { return }
            path.append(.capture(thread))
            photoReview = target
        }
    }

    // Reserve the current shutter generation before dispatching the camera
    // task. An interrupted task must not release a newer capture.
    func beginPhotoCapture() -> UUID {
        let request = camera.generation
        preparingPhoto = request
        return request
    }

    func endPhotoCapture(_ generation: UUID) {
        if preparingPhoto == generation { preparingPhoto = nil }
    }

    // Ownership can change while the camera or image preparation is suspended.
    // A temporarily unavailable review is still bound, but cannot be displayed.
    func finishCapture(_ photo: Draft, generation: UUID) {
        guard ownsCapture(generation) else { return }
        draft = photo
    }

    func finishCapture(_ movie: VideoDraft, generation: UUID) {
        guard ownsCapture(generation), frozenPhotoReview == nil || photoReview != nil,
              directCapture == nil || captureAccess?.isValid == true else {
            movie.discard()
            return
        }
        review = .video(VideoReview(movie, access: photoReview?.access ?? captureAccess))
    }

    /// Ends the recording and keeps its clip. `soundLost` means that the microphone is gone, which review
    /// explains. The finger may still be down then. Returns false and does nothing if there is no clip.
    @discardableResult
    func keepRecording(soundLost: Bool = false) -> Bool {
        guard captureID != nil, let writing = camera.stopKeepingVideo(released: !soundLost, lost: { [weak self] in
            guard let self else { return }
            discardKeptClip()
            if active { alert = VideoCaptureError.interrupted.localizedDescription }
        }) else { return false }
        let clip = KeptClip(target: frozenPhotoReview, access: captureAccess, writing: writing, soundLost: soundLost)
        kept = clip
        clipsKept += 1
        if active { settle(clip) }
        Task {
            let result = await writing.result
            if kept === clip {
                clip.result = result
                showKeptClip()
            } else if case .success(let draft) = result {
                draft.discard()
            }
        }
        return true
    }

    private func showKeptClip() {
        guard active, let clip = kept, clip.settled, let result = clip.result else { return }
        kept = nil
        camera.releaseKeptVideo()
        do {
            let draft = try camera.checked(result.get())
            // A group's review stays hidden until the refresh that follows every return has checked the group.
            guard ownsCapture(camera.generation), directCapture == nil || clip.access?.isValid == true else {
                draft.discard()
                return
            }
            captureAccess = clip.access
            review = .video(VideoReview(draft, access: clip.target?.access ?? clip.access, soundLost: clip.soundLost))
        } catch {
            // The camera drops a clip that lost its picture before it ended.
            let failure = error is CancellationError ? VideoCaptureError.interrupted : error as? VideoCaptureError ?? .invalid
            alert = failure.localizedDescription
        }
    }

    /// Do not open the clip if the app is about to become inactive, or a call to be announced. Siri takes the
    /// microphone first, and iOS makes the app active for an instant while Notification Center is pulled
    /// down over it.
    private func settle(_ clip: KeptClip) {
        clip.settling = Task {
            do { try await Task.sleep(for: settleTime) } catch { return }
            guard !Task.isCancelled else { return }
            clip.settled = true
            showKeptClip()
        }
    }

    /// A reviewed video waits in the same way before it plays again.
    private func settle(_ video: VideoReview) {
        reviewSettling = Task {
            do { try await Task.sleep(for: settleTime) } catch { return }
            guard !Task.isCancelled, active, videoReview === video else { return }
            video.resume()
            // A group's review comes back, and starts, once a refresh has checked the group.
            if canReviewPhoto { video.start() }
        }
    }

    private func discardKeptClip() {
        guard let clip = kept else { return }
        kept = nil
        clip.settling = nil
        clip.writing.cancel()
        if case .success(let draft) = clip.result { draft.discard() }
        camera.discardKeptVideo()
    }

    private var directCapture: UUID? {
        guard active, case .capture(.direct(let id)) = path.last else { return nil }
        return id
    }

    private func ownsCapture(_ generation: UUID) -> Bool {
        guard active, review == nil, camera.generation == generation else { return false }
        if case .capture(let thread) = path.last {
            if case .group(let id) = thread, frozenPhotoReview?.id != id {
                abandonGroupCapture()
                return false
            }
            if case .direct(let id) = thread, friend(id)?.canSend != true { return false }
        } else if !path.isEmpty || page != .camera { return false }
        return true
    }

    private func abandonGroupCapture() {
        if case .capture(.group) = path.last {
            // Leaving stops the camera and invalidates its pending generation.
            path.removeLast()
        } else {
            photoReview = nil
            review = nil
        }
        alert = "Your group membership changed. Check the chat before taking a new snap."
    }

    private var activeThread: ConversationID? {
        guard active, case .conversation(let thread) = path.last else { return nil }
        return thread
    }

    func isViewing(_ peer: UUID) -> Bool { isViewing(.direct(peer)) }

    func isViewing(_ thread: ConversationID) -> Bool { activeThread == thread && canOpenSnaps(in: thread) }

    /// The timer can be changed in the chat itself and on its Details.
    func showsTimer(of thread: ConversationID) -> Bool {
        guard active, let page = path.last else { return false }
        switch (thread, page) {
        case (_, .conversation): return isViewing(thread)
        case (.direct(let peer), .profile(let shown)), (.direct(let peer), .member(_, let shown)):
            return peer == shown && friend(peer)?.canSend == true
        case (.group(let id), .groupDetails(let shown)): return id == shown && destination(for: id) != nil
        default: return false
        }
    }

    /// Nil if a group's last timer couldn't be verified.
    func timer(of thread: ConversationID) -> ChatDuration? {
        switch thread {
        case .direct(let peer): return friend(peer).flatMap { $0.canSend ? $0.policy.duration : nil }
        case .group(let id):
            guard let roster = destination(for: id)?.roster, roster.unavailablePolicy == nil else { return nil }
            return roster.policy.duration
        }
    }

    /// The open chat, or the one whose snaps are being opened from Chats.
    private var viewedThread: ConversationID? { activeThread ?? (active ? sequence?.thread : nil) }

    private func canOpenSnaps(in thread: ConversationID) -> Bool {
        guard viewedThread == thread, threadAccess?.isValid == true else { return false }
        if case .direct(let peer) = thread { return friend(peer)?.canSend == true }
        return true
    }

    func message(for peer: UUID) -> Binding<String> { message(for: .direct(peer)) }

    // A group draft belongs to this author's membership period. Changes to
    // other participants require explicit review without erasing typed text.
    func message(for thread: ConversationID) -> Binding<String> {
        let access = threadAccess
        let displayed: GroupDestination?
        if case .group(let id) = thread { displayed = destination(for: id) }
        else { displayed = nil }
        return Binding {
            guard self.isViewing(thread), let draft = self.messageDraft, draft.thread == thread,
                  access === self.threadAccess, draft.review != nil || draft.access === access else { return "" }
            return draft.text
        } set: { text in
            guard self.isViewing(thread), let access, access === self.threadAccess,
                  self.messageDraft?.submission == nil else { return }
            let answers = self.messageDraft?.thread == thread && self.messageDraft?.reply != nil
            if text.isEmpty, !answers { self.messageDraft = nil }
            else if self.messageDraft?.thread == thread {
                self.messageDraft?.text = text
            } else {
                // One review covers the text and the photos it follows.
                let review = self.library.hasPhotos ? self.libraryOwner?.review : displayed
                self.messageDraft = MessageDraft(thread: thread, access: access, review: review, text: text)
            }
        }
    }

    /// The item that the next text answers, while this phone still has it.
    func reply(in thread: ConversationID) -> ChatItem? {
        guard isViewing(thread), let draft = messageDraft, draft.thread == thread, let reply = draft.reply,
              draft.review != nil || draft.access === threadAccess else { return nil }
        return original(of: reply, in: thread)
    }

    /// Nil drops the reply and keeps the text. Return false if it couldn't change now.
    @discardableResult
    func setReply(_ item: ChatItem?, in thread: ConversationID) -> Bool {
        guard isViewing(thread), let access = threadAccess, messageDraft?.submission == nil, !library.sending
        else { return false }
        guard let item else {
            messageDraft?.reply = nil
            if messageDraft?.text.isEmpty == true { messageDraft = nil }
            return true
        }
        guard item.conversation == thread, item.canAnswer, let reference = item.reference else { return false }
        if messageDraft?.thread != thread {
            var review: GroupDestination?
            if case .group(let id) = thread {
                review = library.hasPhotos ? libraryOwner?.review : destination(for: id)
                guard review != nil else { return false }
            }
            messageDraft = MessageDraft(thread: thread, access: access, review: review, text: "")
        }
        messageDraft?.reply = reference
        return true
    }

    /// Its original was deleted, or its timer ran out. Nothing is left to answer.
    private func dropLostReply() {
        guard let draft = messageDraft, let reply = draft.reply, draft.submission == nil, isViewing(draft.thread),
              original(of: reply, in: draft.thread) == nil else { return }
        messageDraft?.reply = nil
        if draft.text.isEmpty { messageDraft = nil }
    }

    /// The item a reply is about, if this phone still has it.
    func original(of reply: ItemReference, in thread: ConversationID) -> ChatItem? {
        self.thread(for: thread).first { $0.reference == reply && !$0.isNotice }
    }

    func messageReview(for id: UUID) -> GroupDestination? {
        guard destination(for: id) != nil else { return nil }
        if library.hasPhotos, libraryOwner?.thread == .group(id) { return libraryOwner?.review }
        return messageDraft?.thread == .group(id) ? messageDraft?.review : nil
    }

    func approveMessage(_ target: GroupDestination) {
        let thread = ConversationID.group(target.id)
        guard isViewing(thread), messageDraft?.submission == nil, !library.sending, target.canSend,
              destination(for: target.id)?.change(since: target) == nil else { return }
        if messageDraft?.thread == thread { messageDraft?.review = target }
        if libraryOwner?.thread == thread { libraryOwner?.review = target }
    }

    func libraryItems(for thread: ConversationID) -> [LibraryTray.Item] {
        isViewing(thread) && libraryOwner?.thread == thread ? library.items : []
    }

    func openLibrary(for thread: ConversationID) {
        if claimLibrary(for: thread) { library.picking = true }
    }

    /// Nothing is sent yet. What doesn't fit is left out.
    func pastePhotos(_ items: [NSItemProvider], to thread: ConversationID) {
        guard claimLibrary(for: thread) else {
            if library.isFull { alert = "You can send \(LibraryTray.limit) photos at a time." }
            return
        }
        let room = LibraryTray.limit - library.items.count
        addLibrary(items.prefix(room).map { LibraryFile.loader(for: $0, in: pairing.vault) }, to: thread)
        if items.count > room { alert = "You can send \(LibraryTray.limit) photos at a time. The rest weren’t added." }
    }

    /// Photos keep the recipients that were on screen when they were added.
    private func claimLibrary(for thread: ConversationID) -> Bool {
        guard isViewing(thread), let access = threadAccess, !library.sending, !library.isFull else { return false }
        if !library.hasPhotos || libraryOwner?.thread != thread {
            var review: GroupDestination?
            if case .group(let id) = thread {
                guard let target = destination(for: id), target.canSend else { return false }
                review = messageReview(for: id) ?? target
            }
            libraryOwner = LibraryOwner(thread: thread, access: access, review: review)
        }
        return true
    }

    func addLibrary(_ choices: [PhotosPickerItem], to thread: ConversationID) {
        addLibrary(choices.map { LibraryFile.loader(for: $0, in: pairing.vault) }, to: thread)
    }

    /// Works while the chat is still being checked after Control Center closes over the picker. The
    /// next refresh clears the photos if their access is gone.
    func addLibrary(_ loads: [LibraryTray.Load], to thread: ConversationID) {
        guard let owner = libraryOwner, owner.thread == thread, owner.review != nil || owner.access.isValid else { return }
        library.add(loads)
    }

    private func clearLibrary() {
        libraryOwner = nil
        library.clear()
    }

    func thread(for peer: UUID) -> [ChatItem] { thread(for: .direct(peer)) }

    func thread(for thread: ConversationID) -> [ChatItem] {
        guard activeThread == thread else { return [] }
        return viewer.thread(for: thread)
    }

    func policy(for peer: UUID) -> ChatPolicy { policy(for: .direct(peer)) }

    func policy(for thread: ConversationID) -> ChatPolicy {
        guard activeThread == thread else { return .initial }
        return viewer.policy(for: thread)
    }

    func sendMessage(to peer: UUID, expectedPolicy: ChatPolicy) async {
        guard isViewing(peer) else { return }
        let draft = message(for: peer)
        let body = draft.wrappedValue
        guard ChatPacket.isValidText(body) else { return }
        let answered = reply(in: .direct(peer))
        let generation = viewer.generation
        // Keep the conversation available for rollback while the composer
        // accepts the next message and the vault commits this one.
        submissions += 1
        defer { submissions -= 1 }
        draft.wrappedValue = ""
        setReply(nil, in: .direct(peer))
        do {
            _ = try await exchange.sendText(body, to: peer, reply: answered?.reference, expectedPolicy: expectedPolicy)
            await refresh()
            sync()
        } catch {
            await refresh()
            guard isViewing(peer), generation == viewer.generation else { return }
            let next = draft.wrappedValue
            draft.wrappedValue = next.isEmpty ? body : body + "\n" + next
            if let answered, reply(in: .direct(peer)) == nil { setReply(answered, in: .direct(peer)) }
            alert = error is Exchange.Failure ? timerChangeMessage(for: peer) :
                "Couldn’t queue this message. Check verification and storage, then try again."
        }
    }

    func sendPhoto(to peer: UUID, seconds: Int?, retention: Retention, expectedPolicy: ChatPolicy?) async {
        guard active, !saves.covers, let photo = draft?.photo, friend(peer)?.canSend == true else { return }
        submissions += 1
        defer { submissions -= 1 }
        do {
            _ = try await exchange.send(try await withMarks(photo), to: peer, seconds: seconds,
                                        retention: retention, expectedPolicy: expectedPolicy)
            // Even if the app is inactive now, so that a review it keeps can't be sent twice.
            if draft?.photo.digest == photo.digest {
                draft = nil
                page = .chats
                path = [.conversation(peer)]
            }
            await refresh()
            sync()
        } catch {
            await refresh()
            // The phone may have locked since, and the photo is gone then. Only this says that it wasn't sent.
            report(error is Exchange.Failure ? timerChangeMessage(for: peer) :
                "Couldn’t queue the photo. Check verification and storage, then try again.", photo: photo, after: error)
        }
    }

    /// Queues the photos in order, then the text. Each photo leaves the tray once the vault has it, so
    /// a failure keeps only what wasn’t queued. Leaving the chat after this doesn’t take back the send.
    func sendLibrary(_ tray: LibraryTray, then text: String, to thread: ConversationID,
                     policy: ChatPolicy, audience: GroupAudience?) async {
        guard tray === library, tray.canSend, isViewing(thread), let owner = libraryOwner, owner.thread == thread,
              text.isEmpty || ChatPacket.isValidText(text) else { return }
        var access = owner.access
        var target: GroupDestination?
        if case .group(let id) = thread {
            guard let current = destination(for: id), current.canSend, current.roster == audience,
                  policy == current.roster.policy, let review = owner.review, current.change(since: review) == nil else {
                await refresh()
                return
            }
            target = current
            access = current.access
        } else if audience != nil { return }

        let submission = UUID(), answered = reply(in: thread)?.reference
        if messageDraft?.thread == thread { messageDraft?.submission = submission }
        submissions += 1
        tray.sending = true
        defer {
            submissions -= 1
            tray.sending = false
            if messageDraft?.submission == submission { messageDraft?.submission = nil }
        }
        // Leaving empties the tray, so count here.
        let photos = tray.ready
        var queued = 0, failure: Error?
        do {
            for (id, photo) in photos {
                switch thread {
                case .direct(let peer):
                    _ = try await exchange.send(photo, to: peer, seconds: nil, retention: .saved,
                                                expectedPolicy: policy, access: access)
                case .group:
                    guard let audience else { return }
                    _ = try await exchange.sendGroup(.photo(photo, seconds: nil, retention: .saved),
                                                     expected: audience, access: access)
                }
                tray.sent(id)
                queued += 1
            }
            if !text.isEmpty {
                switch thread {
                case .direct(let peer):
                    _ = try await exchange.sendText(text, to: peer, reply: answered, expectedPolicy: policy)
                case .group:
                    guard let audience else { return }
                    _ = try await exchange.sendGroup(.text(text, reply: answered), expected: audience, access: access)
                }
            }
            // Photos alone leave the reply for the text that is still to come.
            if messageDraft?.submission == submission, !text.isEmpty || answered == nil { messageDraft = nil }
        } catch { failure = error }
        await refresh()
        if queued > 0 { sync() }
        guard let failure else { return }
        let message: String
        if case .direct(let peer) = thread, failure is Exchange.Failure {
            message = timerChangeMessage(for: peer)
        } else if let target, let current = destination(for: target.id), current.change(since: target) != nil {
            return // The composer asks for a review.
        } else {
            message = queued == photos.count ?
                "Couldn’t queue this message. Check verification and storage, then try again." :
                "Couldn’t queue every photo. Check verification and storage, then try again."
        }
        report(message)
    }

    /// Something wasn't sent. If this phone's clock is why, nothing else says so.
    private func checkClock(_ relayAhead: TimeInterval) {
        guard abs(relayAhead) > 300, !namedClock else { return }
        namedClock = true
        report("Check this iPhone’s date and time.")
    }

    /// Nothing shows over the privacy cover, so this waits for a return.
    private func report(_ message: String) {
        if active { alert = message } else { missedAlert = message }
    }

    /// A send that stopped because the app became inactive leaves the photo in review, so nothing is
    /// wrong. If the phone turns out to be locking, the photo goes a moment later.
    func report(_ message: String, photo: SealedPhoto, after error: Error) {
        guard error is CancellationError, draft?.photo.digest == photo.digest else { return report(message) }
        if !active { alertIfLost = message }
    }

    func sendVideo(playback: VideoPlayback, retention: Retention, to thread: ConversationID,
                   audience: GroupAudience?, policy: ChatPolicy?) async {
        guard let video = videoReview, let reviewed = videoMetadata, video.submission == nil,
              video.capabilityError == nil, canReviewPhoto, !saves.busy, // Sending deletes the clip.
              path.isEmpty || path.last == .capture(thread) else { return }
        let friend = if case .direct(let peer) = thread { self.friend(peer) } else { nil as Friend? }
        func approved() -> Bool {
            guard active, videoReview === video, video.hasAccess, !Task.isCancelled else { return false }
            switch thread {
            case .direct(let id):
                guard audience == nil, let friend, let current = self.friend(id), current.canSend,
                      current.card == friend.card else { return false }
                return retention != .saved || policy == current.policy
            case .group(let id):
                guard let prior = photoReview, let current = destination(for: id),
                      current.canSend, current.change(since: prior) == nil, current.roster == audience
                else { return false }
                return retention != .saved || policy == current.roster.policy
            }
        }
        guard approved() else { return }
        submissions += 1
        defer { submissions -= 1 }
        let task = Task {
            defer {
                video.submission = nil
                // The app became inactive first. If it is already back, the preview waited for this.
                if Task.isCancelled, videoReview === video, canReviewPhoto { video.start() }
            }
            guard approved() else { return }
            var consuming = false
            do {
                let preflight = try await exchange.preflightVideo(to: thread, audience: audience,
                                                                  needs: reviewed.capability)
                await refresh()
                guard approved() else { return }
                consuming = true
                try video.draft.requireSpaceToSeal(muted: video.muted)
                video.stop()
                let files = try pairing.vault.videoFiles
                var (sealed, metadata) = try await Self.seal(video.draft, muted: video.muted, in: files)
                metadata.caption = reviewed.caption
                metadata.drawing = reviewed.drawing
                guard approved() else {
                    try? FileManager.default.removeItem(at: files.staging.appending(path: sealed.assetID.uuidString))
                    throw GroupService.Failure.conflict
                }
                _ = try await exchange.sendVideo(sealed, draft: metadata, reviewed: preflight, playback: playback,
                                                 retention: retention, expectedPolicy: policy)
                if videoReview === video {
                    video.submission = nil
                    review = nil
                    page = .chats
                    path = [.conversation(thread)]
                }
                await refresh()
                sync()
            } catch {
                guard active, videoReview === video, !Task.isCancelled else { return }
                if consuming {
                    video.submission = nil
                    // Nothing throws once the vault has queued the clip, so a kept clip was never sent.
                    switch error {
                    case VideoTransfer.Failure.unsupported, Exchange.Failure.policyChanged,
                         GroupService.Failure.conflict, is Pairing.Failure, is CancellationError: review = nil
                    default: video.start()
                    }
                }
                switch error {
                case VideoTransfer.Failure.unsupported:
                    if consuming { alert = VideoReview.CapabilityError.updateRequired.message(friend: friend?.groupName) }
                    else { video.capabilityError = .updateRequired }
                case Exchange.Failure.policyChanged, GroupService.Failure.conflict:
                    alert = "The recipients or chat timer changed. Review them before sending again."
                case is Pairing.Failure:
                    alert = "Check verification before sending a video."
                case is CancellationError: break
                case VideoCaptureError.insufficientSpaceToMute:
                    alert = VideoCaptureError.insufficientSpaceToMute.localizedDescription
                case VideoCaptureError.insufficientSpace, CocoaError.fileWriteOutOfSpace:
                    alert = VideoCaptureError.insufficientSpace.localizedDescription
                default:
                    alert = consuming ? "Couldn’t queue the video. Check storage and try again." :
                        "Couldn’t check video support. Check your connection and try again."
                }
                await refresh()
            }
        }
        video.submission = task
        await task.value
    }

    /// Leaves the source alone, so a failure does not lose the clip.
    nonisolated static func seal(_ source: VideoDraft, muted: Bool,
                                         in files: VideoFiles) async throws -> (SealedVideo, VideoMetadata) {
        let draft = muted ? try await source.mutedCopy() : source
        defer { if draft !== source { draft.discard() } }
        try Task.checkCancellation()
        return (try files.sealRecording(file: draft.url, id: UUID()), draft.metadata)
    }

    @discardableResult
    func sendGroup(_ content: GroupContent, expected: GroupAudience) async -> Bool {
        let thread = ConversationID.group(expected.id)
        guard let current = destination(for: expected.id), current.roster == expected else {
            await refresh()
            return false
        }
        let submission = UUID()
        switch content {
        case .text(let text, let reply):
            guard isViewing(thread), current.canSend, messageDraft?.text == text,
                  self.reply(in: thread)?.reference == reply, messageDraft?.submission == nil,
                  let review = messageReview(for: expected.id), current.change(since: review) == nil else { return false }
            messageDraft?.submission = submission
        case .photo(let photo, _, _):
            guard draft?.photo.digest == photo.digest, current.canSend, !saves.covers,
                  path.isEmpty || path.last == .capture(thread),
                  let photoReview, current.change(since: photoReview) == nil else { return false }
        case .timer:
            guard showsTimer(of: thread), current.timerAudience == expected else { return false }
        }
        submissions += 1
        // Keep the submitted review intact on failure. Navigation can discard
        // it and start another draft with the very same text during the write.
        defer {
            submissions -= 1
            if messageDraft?.submission == submission { messageDraft?.submission = nil }
        }
        do {
            var sent = content
            if case .photo(let photo, let seconds, let retention) = content {
                sent = .photo(try await withMarks(photo), seconds: seconds, retention: retention)
            }
            _ = try await exchange.sendGroup(sent, expected: expected, access: current.access)
            switch content {
            case .text:
                if messageDraft?.submission == submission { messageDraft = nil }
            case .photo(let photo, _, _):
                if draft?.photo.digest == photo.digest {
                    draft = nil
                    page = .chats
                    path = [.conversation(thread)]
                }
            case .timer: break
            }
            await refresh()
            sync()
            return true
        } catch {
            await refresh()
            if case .timer = content { return false }
            let message = "Couldn’t queue this send. Check verification and storage, then try again."
            if case .photo(let photo, _, _) = content,
               !active || error is CancellationError || draft?.photo.digest != photo.digest {
                report(message, photo: photo, after: error) // As for a photo to one friend.
            } else if active, let target = destination(for: expected.id), target.change(since: current) == nil {
                alert = message // Otherwise the review shows what changed.
            }
            return false
        }
    }

    private func timerChangeMessage(for peer: UUID) -> String {
        guard let friend = friend(peer), friend.canSend else { return "Check verification before sending again." }
        return "The chat timer changed to \(friend.policy.duration.label). Review it before sending again."
    }

    func authorName(of item: ChatItem) -> String {
        if item.outgoing || item.author == inbox.card?.id { return "You" }
        if case .group(let id) = item.conversation, let peer = item.author {
            return details(for: id)?.name(peer) ?? "Member"
        }
        return friend(item.peer)?.name ?? "Your friend"
    }

    /// The names of those who opened a snap in a group, the first one first.
    func openers(of item: ChatItem) -> String? {
        guard item.isSnap, case .group(let id) = item.conversation, !item.readers.isEmpty else { return nil }
        let details = details(for: id)
        return item.readers.map { details?.name($0.id) ?? "Member" }.formatted(.list(type: .and))
    }

    /// Who opened a snap, for whoever holds it.
    func openNote(for item: ChatItem) -> String? {
        guard item.isSnap else { return nil }
        if item.group != nil {
            if let names = openers(of: item) { return "Opened by \(names)" }
            return item.stage == .sent || item.stage == .delivered ? "Nobody has opened this yet" : nil
        }
        guard item.outgoing, let at = item.readers.first?.at else { return nil }
        return "Opened \(MessageTime.full(Date(timeIntervalSince1970: Double(at) / 1000), now: wall()))"
    }

    func canReveal(_ item: ChatItem) -> Bool {
        isViewing(item.conversation) && viewer.canReveal(item)
    }

    func openPhoto(_ id: UUID, in thread: ConversationID) {
        guard case .photo = self.thread(for: thread).first(where: { $0.id == id })?.content else { return }
        openSnap(id, in: thread)
    }

    func openSnap(_ id: UUID, in thread: ConversationID) {
        zoom.makeWay()
        let generation = viewer.generation
        Task {
            guard isViewing(thread), generation == viewer.generation, !viewer.isOpening, !viewer.isPresenting,
                  let item = self.thread(for: thread).first(where: { $0.id == id }) else {
                // A second tap can come while the first one's picture opens.
                if zoom.lifted == id, !viewer.isOpening, !viewer.isPresenting { zoom.drop() }
                return
            }
            do {
                try await open(item)
            } catch {
                if zoom.lifted == id { zoom.drop() }
                if generation == viewer.generation, isViewing(thread) { alert = "Couldn’t open this snap." }
            }
            await refresh()
        }
    }

    func replay(_ id: UUID, video: Bool) {
        zoom.makeWay()
        do {
            if video { try viewer.replayVideo(id) } else { _ = try viewer.replay(id) }
        } catch {
            // AirPlay leaves it for later.
            alert = viewer.replayIDs.contains(id) ? "Couldn’t play this video." : "That replay is no longer available."
        }
    }

    private func open(_ item: ChatItem) async throws {
        switch item.content {
        case .photo: _ = try await viewer.open(item.id, now: wall())
        case .video: try await viewer.openVideo(item.id, now: wall())
        case .text, .setting, .savedNotice: throw Viewer.Failure.unavailable
        }
    }

    /// Snaps opened from Chats, one after another. Their chat stays closed, so none of its messages
    /// are read and no timers start.
    @MainActor @Observable
    fileprivate final class SnapSequence {
        let thread: ConversationID
        var tried: Set<UUID> = []
        var failed = false
        /// A video failed or was interrupted after some of it was seen.
        var stopped = false
        /// When X was first pressed, before the snap was visible. Nothing follows that one.
        var closing: ContinuousClock.Instant?
        var loading: Task<Void, Never>?

        init(_ thread: ConversationID) { self.thread = thread }
    }
    private var sequence: SnapSequence? {
        didSet { if oldValue !== sequence { oldValue?.loading?.cancel() } }
    }
    /// Snaps cover the screen, including while the next one loads.
    var showsSnaps: Bool { viewer.isPresenting || sequence != nil }
    /// Inside a chat, the video whose X was pressed before its first frame.
    private var closing: (video: UUID, at: ContinuousClock.Instant)?
    /// When X was first pressed on this snap, if that did not close it.
    private var closePressed: ContinuousClock.Instant? {
        if let sequence { return sequence.closing }
        return closing?.video == viewer.appearance ? closing?.at : nil
    }
    /// X was pressed, but a snap that is already spent appears first.
    var closeRequested: Bool {
        (viewer.isOpening || viewer.isWaitingForFrame) && closePressed != nil
    }
    var inSnapSequence: Bool { sequence != nil }
    /// The message whose picture is out of its thumbnail. Until the viewer has it, the thumbnail stays.
    var emptyThumbnail: UUID? { viewer.isPresenting || zoom.leaving != nil ? zoom.lifted : nil }
    /// What is on screen came out of a thumbnail in the chat.
    var showsLifted: Bool { zoom.lifted != nil && zoom.lifted == viewer.shownID }
    /// It hasn't reached its place yet, so the chat can be seen around it.
    var isGrowing: Bool { showsLifted && !zoom.hasLanded }
    /// The chat can't be used, although it can be seen while a picture leaves it or comes back.
    var coversChat: Bool { showsSnaps || zoom.leaving != nil }
    var liftedItem: ChatItem? {
        guard let id = zoom.lifted, let thread = activeThread else { return nil }
        return self.thread(for: thread).first { $0.id == id }
    }

    private func returnPicture(_ ending: Viewer.Ending) {
        let shown = viewer.isPresenting && showsLifted
        zoom.closed(by: ending, image: shown ? viewer.image ?? zoom.still : nil)
    }

    /// Opens the unopened snaps of a chat, oldest first, without entering it.
    func openSnaps(in thread: ConversationID) {
        guard active, path.isEmpty, review == nil, !showsSnaps, !viewer.isOpening, !stories.isOpen else { return }
        viewer.dropReplays(outside: thread)
        let run = SnapSequence(thread)
        sequence = run
        showNext(in: run)
    }

    private func showNext(in run: SnapSequence) {
        guard run.loading == nil else { return }
        run.loading = Task {
            // Each step takes a new list, so that new snaps are included and expired ones are not.
            await refresh()
            while sequence === run, canOpenSnaps(in: run.thread),
                  let item = viewer.thread(for: run.thread).first(where: { $0.isUnopenedSnap && !run.tried.contains($0.id) }) {
                run.tried.insert(item.id)
                do {
                    try await open(item)
                    guard sequence === run else { return }
                    run.loading = nil
                    guard viewer.isPresenting else { // Lost since, unseen.
                        run.failed = true
                        break
                    }
                    await refresh()
                    return
                } catch Viewer.Failure.spent {
                    guard sequence === run else { return }
                    run.failed = true
                    break
                } catch {
                    // It is still unopened, so nothing is lost by going on.
                    guard sequence === run else { return }
                    if run.closing != nil { break }
                    run.failed = true
                    await refresh()
                }
            }
            if sequence === run { endSequence() }
        }
    }

    private func snapEnded(_ ending: Viewer.Ending, visible: Bool) {
        guard let run = sequence else {
            if ending == .failed { alert = "Couldn’t play this video." }
            return
        }
        switch ending {
        case .closed, .removed: endSequence()
        // The next one could be spent unseen for the same reason.
        case .failed, .interrupted:
            run.failed = true
            run.stopped = visible
            endSequence()
        // Nor is the next one shown behind a save.
        case .finished: if run.closing != nil || saves.covers || saves.busy { endSequence() } else { showNext(in: run) }
        }
    }

    private func endSequence() {
        guard let run = sequence else { return }
        sequence = nil
        threadAccess = nil
        viewer.leaveConversation(keepingReplays: true)
        guard active else { return }
        if run.failed, alert == nil {
            alert = run.stopped ? "Playback stopped." : run.tried.count == 1 ? "Couldn’t open this snap." : "Couldn’t open every snap."
        }
        Task { await refresh() }
    }

    /// The X. A snap that is not visible yet may already be spent. Then it still appears, and the next X
    /// closes it. A second X closes a video that is still loading, but not as part of a double press.
    func closeSnap() {
        if let closePressed, .now - closePressed < viewer.tapDelay { return }
        guard let run = sequence else {
            guard viewer.isWaitingForFrame, !closeRequested else { return viewer.dismiss(.closed) }
            closing = (viewer.appearance, .now)
            return
        }
        guard viewer.isOpening || (viewer.isWaitingForFrame && run.closing == nil) else { return endSequence() }
        guard run.closing == nil else { return }
        run.closing = .now
        run.loading?.cancel()
    }

    // The row can measure and decode during prefetch. It may only start a
    // countdown when its content bounds are visible and uncovered.
    @discardableResult
    func markSeen(_ id: UUID) async -> Bool {
        guard let thread = activeThread else { return false }
        do {
            guard try await viewer.markSeen(id, in: thread) else { return false }
            syncSoon() // Its author is waiting to hear.
            await refresh()
            return isViewing(thread)
        } catch {
            return false
        }
    }

    func reactionSupport(for id: UUID) async -> ReactionSupport {
        let now = wall()
        let support = try? await pairing.vault.inspect { state, _ in
            state.history[id].map { state.reactionSupport(for: $0, at: now) }
        }
        return (support ?? nil) ?? .unavailable
    }

    /// Nil removes your reaction. The vault has the change, and its place in the queue, before this
    /// returns. If the app closes before the sync, the next one sends it.
    func react(_ emoji: String?, to id: UUID) async {
        guard let thread = activeThread, isViewing(thread) else { return }
        reactionSync?.cancel()
        let now = friendTime
        var saved = false
        do {
            try await pairing.vault.transaction { state in
                guard state.history[id]?.conversation == thread else { throw Reaction.Failure.unavailable }
                try state.react(emoji, to: id, now: now)
            }
            saved = true
        } catch {}
        // Even after a failure, for the earlier change whose wait this one ended.
        syncSoon()
        await refresh()
        if !saved, isViewing(thread) { alert = "Couldn’t change your reaction. Please try again." }
    }

    /// Asks someone from a group, or says yes if they asked first.
    func offerFriendship(to peer: UUID, in group: UUID) async {
        do {
            let now = Int64(wall().timeIntervalSince1970 * 1000)
            try await pairing.vault.transaction { try $0.offerFriendship(to: peer, in: group, now: now) }
        } catch { alert = "Couldn’t send this request. Try again." }
        await refresh()
        sync()
    }

    /// Nil takes the icon away. Everyone in the group sees the change.
    func setGroupIcon(_ emoji: String?, for id: UUID) async {
        do {
            let now = Int64(wall().timeIntervalSince1970 * 1000)
            try await pairing.vault.transaction { try $0.setGroupIcon(emoji, for: id, now: now) }
            await refresh()
            syncSoon()
        } catch { alert = "Couldn’t change the icon. Try again." }
    }

    /// A reaction or a receipt is waiting. Several in a row go together.
    func syncSoon() {
        reactionSync?.cancel()
        guard active else { return }
        reactionSync = Task {
            do { try await Task.sleep(for: reactionDelay) } catch { return }
            sync()
        }
    }

    func deleteItem(_ id: UUID) async throws {
        let thread: ConversationID
        if let activeThread { thread = activeThread }
        else if active, case .profile(let peer) = path.last { thread = .direct(peer) }
        else { throw Viewer.Failure.unavailable }
        if zoom.lifted == id { zoom.drop() }
        do { try await viewer.deleteItem(id, in: thread) }
        catch {
            // Restore the optimistically removed row if the vault couldn't commit.
            await refresh()
            throw error
        }
        await refresh()
    }

    /// Inactive is not gone. Control Center, Siri or an alert may be on top, so a recording ends and is
    /// kept, and a photo or video in review stays, as do photos chosen from the library. A save goes on.
    func setActive(_ value: Bool) {
        guard value else { return deactivate(keepingRecording: true) }
        guard !active else { return }
        active = true
        pairing.vault.setActive(true)
        alertIfLost = nil
        if let missedAlert {
            alert = missedAlert
            self.missedAlert = nil
        }
        viewer.setActive(true)
        alerts?.opened()
        if let kept {
            photoReview = kept.target
            settle(kept)
        }
        if let video = videoReview { settle(video) }
        poll = Task {
            var asked = ContinuousClock.now - .seconds(60)
            while !Task.isCancelled {
                await refresh()
                if syncsSoon(at: wall()) || .now - asked >= .seconds(60) {
                    asked = .now
                    sync()
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
            }
        }
        listening = Task { await listen() }
    }

    /// What failed is tried again as often as without a connection, and what the relay refused once its wait ends.
    func syncsSoon(at now: Date) -> Bool {
        !live || offline || resend.map { $0 <= now } == true
    }

    private func listen() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                guard let events = try await exchange.live() else { return }
                for try await event in events {
                    let connected = !live
                    live = true
                    failures = 0
                    // Something can have arrived while nothing listened.
                    if connected || event == .changed { sync() }
                }
            } catch {}
            guard !Task.isCancelled else { return }
            live = false
            failures += 1
            do { try await Task.sleep(for: retryDelay(failures)) } catch { return }
        }
    }

    /// Up to a minute, and never in step with every other phone that lost the same relay.
    @ObservationIgnored var retryDelay: (Int) -> Duration = { failures in
        .seconds(Double(min(60, 1 << min(failures, 6))) * .random(in: 0.5...1))
    }

    /// The app is in the background or the phone is locking. iOS makes the app inactive first, so this
    /// also discards what was kept then.
    func leave() {
        saves.leave()
        discardKeptClip()
        deactivate(keepingRecording: false)
        if let alertIfLost { report(alertIfLost) }
        alertIfLost = nil
        review = nil
        postsStory = false
        photoReview = nil
        captureAccess = nil
        clearLibrary()
        pairing.vault.setActive(false)
        Relay.disconnect()
    }

    private func deactivate(keepingRecording: Bool) {
        guard active else { return }
        active = false
        saves.appInactive()
        sequence = nil
        viewer.setActive(false)
        zoom.drop()
        stories.clear()
        reviewSettling?.cancel()
        kept?.settling = nil
        kept?.settled = false
        // A call takes a recording away, but not a photo or video already in review.
        if camera.callGoesOn { discardKeptClip() }
        else if keepingRecording { keepRecording() }
        threadAccess = nil
        destinations = [:]
        messageDraft = nil
        if review == nil {
            captureAccess = nil
            photoReview = nil
        } else {
            // Its recipients and access stay too, and are checked again on return.
            videoReview?.suspend()
        }
        poll?.cancel()
        listening?.cancel()
        live = false
        reactionSync?.cancel()
        syncing?.cancel()
        syncing = nil
        needsSync = false
        captureID = nil
        camera.stop()
    }

    func refresh() async {
        await settleSaves()
        let destination = viewedThread, generation = viewer.generation, now = wall()
        let groupID = active ? path.last?.groupID : nil
        let reply = directCapture
        let mainReview = active && path.isEmpty && review != nil ? camera.generation : nil
        do {
            let (next, shelf, thread, targets, deadline, progress, grant) = try await pairing.vault.transaction { state, vault in
                let deadline = state.sweepPhotos(at: now)
                let thread = destination.flatMap { VerifiedThread(for: $0, state: state, vault: vault) }
                // Keep these rosters off the Chats list. The main camera
                // needs the displayed choices only while reviewing a snap.
                var targets: [UUID: GroupDestination] = [:]
                if let groupID {
                    targets[groupID] = GroupDestination(groupID, state: state, vault: vault, now: now)
                } else if mainReview != nil {
                    for id in state.groups.keys where state.groups[id]?.active == true {
                        targets[id] = GroupDestination(id, state: state, vault: vault, now: now)
                    }
                }
                var progress: [UUID: UploadState] = [:]
                for item in thread?.items ?? [] {
                    guard let transfer = state.videoOutbox[item.id], let manifest = state.videoAssets[item.id]
                    else { continue }
                    progress[item.id] = UploadState(transfer, manifest)
                }
                let grant = reply.flatMap { state.canTransferVideo(to: $0) ? vault.viewingAccess(for: $0) : nil }
                return (Inbox(state, now: now), StoryShelf(state, now: now), thread, targets, deadline, progress, grant)
            }
            guard generation == viewer.generation, destination == viewedThread, reply == directCapture,
                  groupID == (active ? path.last?.groupID : nil) else { return }
            viewer.update(thread, deadline: deadline)
            // It can expire on its way back too.
            if let copy = zoom.leaving, thread?.items.contains(where: { $0.id == copy.id }) != true { zoom.drop() }
            uploads = progress
            threadAccess = thread?.access
            // A successful refresh can restore a hidden draft only to its
            // original author, in that same period of active membership.
            func stillOwns(_ review: GroupDestination) -> Bool {
                guard let card = next.card, review.details.members.contains(where: { $0.isMe && $0.id == card.id }),
                      let author = review.roster.member(card.id), author.card == card,
                      let target = targets[review.id], target.details.active else { return false }
                return target.roster.member(card.id) == author
            }
            // An inactive app asks about no group. That says nothing about the one its review is for.
            if active, !path.isEmpty || mainReview == (review == nil ? nil : camera.generation) {
                destinations = targets
                if let review = frozenPhotoReview, !stillOwns(review) { abandonGroupCapture() }
            }
            if let review = messageDraft?.review {
                if !stillOwns(review) { messageDraft = nil }
            } else if messageDraft?.access.isValid == false { messageDraft = nil }
            if let owner = libraryOwner {
                // An inactive app doesn’t ask about the group.
                if let review = owner.review { if active, !stillOwns(review) { clearLibrary() } }
                else if !owner.access.isValid { clearLibrary() }
            }
            inbox = next
            self.shelf = shelf
            stories.update(shelf)
            dropLostReply()
            if reply != nil {
                if videoReview != nil, grant == nil || captureAccess !== grant { path.removeLast() }
                else { captureAccess = grant }
            }
            if !loaded { alert = nil }
            loaded = true
            alerts?.update(self)
        } catch {
            guard generation == viewer.generation else { return }
            threadAccess = nil
            destinations = [:]
            videoReview?.stop()
            // Hide group drafts until the vault can authenticate the author.
            // Preserve both original reviews so a retry cannot change targets.
            if messageDraft?.review == nil { messageDraft = nil }
            viewer.leaveConversation()
            stories.clear()
            if active { alert = "Unlock this iPhone and check available storage, then try again." }
        }
    }

    /// A notification can be here before its message.
    func awaitNews(in thread: ConversationID) {
        awaited = (thread, syncs)
        sync()
    }

    /// From the tap on a notification until its message is here, or didn't come.
    func isLoading(_ thread: ConversationID) -> Bool { awaited?.thread == thread }

    /// Shows what a sync stored while it goes on.
    private func took(_ stored: Bool, failed: Bool?, in sync: Int) async {
        guard active else { return }
        if let failed { offline = failed }
        if stored { await refresh() }
        stopWaiting(after: sync)
    }

    private func stopWaiting(after sync: Int) {
        if let awaited, awaited.syncs < sync { self.awaited = nil }
    }

    private func exchangeAll() async throws -> Exchange.SyncResult {
        syncs += 1
        let sync = syncs
        let progress: @Sendable (UUID, Double) -> Void = { [weak self] id, fraction in
            Task { @MainActor in self?.noteUpload(id, fraction) }
        }
        let refused: @Sendable (TimeInterval) -> Void = { [weak self] ahead in
            Task { @MainActor in self?.checkClock(ahead) }
        }
        let taken: @Sendable (Bool, Bool?) -> Void = { [weak self] stored, failed in
            Task { @MainActor in await self?.took(stored, failed: failed, in: sync) }
        }
        return try await VideoTransfer.$progress.withValue(progress) {
            try await Relay.$refused.withValue(refused) {
                try await Exchange.$taken.withValue(taken) { try await exchange.syncAll(now: wall()) }
            }
        }
    }

    func sync() {
        guard active, inbox.card != nil else { return }
        if syncing != nil {
            needsSync = true
            exchange.hurry()
            return
        }
        syncing = Task {
            repeat {
                needsSync = false
                resend = nil
                do {
                    let result = try await exchangeAll()
                    guard !Task.isCancelled else { return }
                    offline = result.failure != nil
                    resend = result.resend
                    // Something else may fail for hours. Video goes on without waiting for the next poll.
                    if result.moreVideo { needsSync = true }
                } catch { if !Task.isCancelled { offline = true } }
                guard !Task.isCancelled else { return }
                await refresh()
                guard !Task.isCancelled else { return }
                // It may have failed before it got to the inbox.
                stopWaiting(after: syncs)
            } while needsSync
            syncing = nil
        }
    }
}
