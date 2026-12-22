import SwiftUI

struct Friend: Identifiable, Sendable {
    let card: Card
    let name: String
    let localName: String?
    let groupName: String
    let changed: Bool
    let canSend: Bool
    let connectedByLink: Bool
    let verified: Bool
    let waiting: Bool
    let policy: ChatPolicy
    var id: UUID { card.id }

    var state: String {
        if changed { return "Identity changed" }
        if verified { return "Verified" }
        if canSend { return "Connected" }
        return waiting ? "Waiting for verification" : "Verify identity"
    }
}

struct Inbox: Sendable {
    let videoQuality: VideoQuality?
    struct BlockedCopy: Identifiable, Sendable {
        let id: UUID
        let sent: Date
    }

    let blockedCopies: [UUID: [BlockedCopy]]
    private let blockedGroupCopies: [UUID: [BlockedCopy]]
    let activity: [UUID: ChatActivity]
    let groupActivity: [UUID: ChatActivity]
    let card: Card?
    let enrollmentPending: Bool
    let requests: FriendRequests
    let friends: [Friend]
    let groups: [GroupSummary]
    let groupCapacity: Int?
    let creatingGroups: [String]

    init(_ state: LocalState) {
        videoQuality = state.videoQuality
        enrollmentPending = state.account?.enrollmentPending == true
        card = try? state.enrolled().card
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
                case .setting, .photo, .video: break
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
            GroupSummary($0, state: state, activity: groupActivity[$0.roster.id])
        }
        groupCapacity = state.groupCapacity
        creatingGroups = (state.pendingGroupChanges ?? [:]).values.compactMap {
            $0.request.operation == .create ? $0.introduction?.title : nil
        }.sorted()
        let groupNames = state.groupDisplayNames()
        let directNames = state.groupDisplayNames(friendsOnly: true)
        friends = state.contacts.values.filter(\.isFriend).map {
            Friend(card: $0.card, name: directNames[$0.card.id] ?? "Friend",
                   localName: state.friendNames?[$0.card.id], groupName: groupNames[$0.card.id] ?? "Member",
                   changed: $0.changed, canSend: $0.canSend, connectedByLink: $0.connectedByLink,
                   verified: $0.canSend && $0.comparedLocally,
                   waiting: $0.comparedLocally && !$0.canSend,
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

    func blockedCopies(for thread: ConversationID) -> [BlockedCopy] {
        switch thread {
        case .direct(let peer): blockedCopies[peer] ?? []
        case .group(let id): blockedGroupCopies[id] ?? []
        }
    }
}

enum Screen: Hashable {
    case inPerson, reviewLink
    case add, conversation(ConversationID), verify(UUID), capture(ConversationID)
    case newGroup, addMembers(UUID), groupDetails(UUID), groupVerification(group: UUID, peer: UUID)

    static func conversation(_ peer: UUID) -> Self { .conversation(.direct(peer)) }

    static func capture(_ peer: UUID) -> Self { .capture(.direct(peer)) }

    var groupID: UUID? {
        switch self {
        case .conversation(.group(let id)), .capture(.group(let id)), .addMembers(let id),
             .groupDetails(let id), .groupVerification(let id, _): id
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
    let camera: Camera
    var page = HomePage.camera {
        didSet {
            if page != .camera && oldValue == .camera {
                camera.stop()
                captureID = nil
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
                if let thread = messageDraft?.thread {
                    let sameGroup = messageDraft?.review.map { path.last?.groupID == $0.id } == true
                    if path.first != .conversation(thread) ||
                        (!sameGroup && path != [.conversation(thread)] && path != [.conversation(thread), .capture(thread)]) {
                        messageDraft = nil
                    }
                }
                photoReview = nil
                captureAccess = nil
                threadAccess = nil
                viewer.leaveConversation()
                camera.stop()
                captureID = nil
                review = nil
                destinations = destinations.filter { $0.key == path.last?.groupID }
                if active, activeThread != nil || path.last?.groupID != nil { Task { await refresh() } }
                if active, case .capture(.direct) = path.last { Task { await refresh() } }
            }
        }
    }
    enum CaptureDraft {
        case photo(Draft)
        case video(VideoReview)
    }
    var captureID: UUID? {
        didSet {
            if captureID == nil {
                camera.onVideoLimit = nil
                camera.onVideoInterruption = nil
            }
        }
    }
    var cameraIdle: Bool { captureID == nil && preparingPhoto != camera.generation && review == nil }
    private(set) var review: CaptureDraft? {
        didSet {
            if case .video(let video) = oldValue { video.discard() }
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
    private var uploads: [UUID: String] = [:]
    func videoProgress(for item: ChatItem) -> String? {
        guard isViewing(item.conversation), item.outgoing, case .video = item.content else { return nil }
        return uploads[item.id]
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
    private var poll: Task<Void, Never>?
    private var syncing: Task<Void, Never>?
    private var needsSync = false
    private let wall: () -> Date
    private var threadAccess: ViewingAccess?
    private var captureAccess: ViewingAccess?
    private struct MessageDraft {
        let thread: ConversationID
        let access: ViewingAccess
        var review: GroupDestination?
        var text: String
        var submission: UUID?
    }
    private var messageDraft: MessageDraft?
    private var submissions = 0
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
        let url = text.utf8.count <= 1024 ? URL(string: text, encodingInvalidCharacters: false) : nil
        linkEvent = LinkEvent(url: url?.absoluteString == text ? url : nil)
    }

    var readyFriendLinkID: UUID? {
        guard let linkEvent, loaded, active, alert == nil,
              submissions == 0, cameraIdle, messageDraft == nil,
              !viewer.isOpening, !viewer.isPresenting, viewer.replayID == nil else { return nil }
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
        page = .chats
        if path.last != .reviewLink { path.append(.reviewLink) }
    }

    init(vault: Vault, relay: Relay, camera: Camera, wall: @escaping () -> Date = Date.init) {
        self.camera = camera
        camera.useVideoStorage(in: vault)
        self.wall = wall
        pairing = Pairing(vault: vault, relay: relay)
        groups = GroupService(vault: vault, relay: relay)
        exchange = Exchange(vault: vault, relay: relay)
        viewer = Viewer(vault: vault, wall: wall, monotonic: { .now })
        viewer.refreshSession = { [weak self] in await self?.refresh() }
        viewer.playbackFailed = { [weak self] in self?.alert = "Couldn’t play this video." }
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
        return try Session(vault: Vault(), relay: relay, camera: Camera())
    }

    func friend(_ id: UUID) -> Friend? { inbox.friends.first { $0.id == id } }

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

    func isViewing(_ thread: ConversationID) -> Bool {
        guard activeThread == thread, threadAccess?.isValid == true else { return false }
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
            if text.isEmpty { self.messageDraft = nil }
            else if self.messageDraft?.thread == thread {
                self.messageDraft?.text = text
            } else {
                self.messageDraft = MessageDraft(thread: thread, access: access, review: displayed, text: text)
            }
        }
    }

    func messageReview(for id: UUID) -> GroupDestination? {
        guard destination(for: id) != nil, messageDraft?.thread == .group(id) else { return nil }
        return messageDraft?.review
    }

    func approveMessage(_ target: GroupDestination) {
        guard isViewing(.group(target.id)), messageDraft?.thread == .group(target.id),
              messageDraft?.submission == nil, target.canSend,
              destination(for: target.id)?.change(since: target) == nil else { return }
        messageDraft?.review = target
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
        let generation = viewer.generation
        // Keep the conversation available for rollback while the composer
        // accepts the next message and the vault commits this one.
        submissions += 1
        defer { submissions -= 1 }
        draft.wrappedValue = ""
        do {
            _ = try await exchange.sendText(body, to: peer, expectedPolicy: expectedPolicy)
            await refresh()
            sync()
        } catch {
            await refresh()
            guard isViewing(peer), generation == viewer.generation else { return }
            let next = draft.wrappedValue
            draft.wrappedValue = next.isEmpty ? body : body + "\n" + next
            alert = error is Exchange.Failure ? timerChangeMessage(for: peer) :
                "Couldn’t queue this message. Check verification and storage, then try again."
        }
    }

    func sendPhoto(to peer: UUID, seconds: Int?, retention: Retention, expectedPolicy: ChatPolicy?) async {
        guard active, let photo = draft?.photo, friend(peer)?.canSend == true else { return }
        submissions += 1
        defer { submissions -= 1 }
        do {
            _ = try await exchange.send(photo, to: peer, seconds: seconds,
                                        retention: retention, expectedPolicy: expectedPolicy)
            if active, draft?.photo.digest == photo.digest {
                draft = nil
                page = .chats
                path = [.conversation(peer)]
            }
            await refresh()
            sync()
        } catch {
            await refresh()
            guard active, draft?.photo.digest == photo.digest else { return }
            alert = error is Exchange.Failure ? timerChangeMessage(for: peer) :
                "Couldn’t queue the photo. Check verification and storage, then try again."
        }
    }

    func setVideoQuality(_ value: VideoQuality) async throws {
        guard active, let owner = inbox.card else { throw Pairing.Failure.notReady }
        try await pairing.vault.transaction { state in
            guard try state.enrolled().card == owner else { throw Pairing.Failure.identityChanged }
            state.videoQuality = value
        }
        await refresh()
    }

    func sendVideo(playback: VideoPlayback, retention: Retention, to thread: ConversationID,
                   audience: GroupAudience?, policy: ChatPolicy?) async {
        guard let video = videoReview, video.submission == nil, video.capabilityError == nil, canReviewPhoto,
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
            defer { video.submission = nil }
            guard approved() else { return }
            var consuming = false
            do {
                let preflight = try await exchange.preflightVideo(to: thread, audience: audience)
                await refresh()
                guard approved() else { return }
                consuming = true
                video.stop()
                let files = try pairing.vault.videoFiles
                let (sealed, metadata) = try await Self.seal(video.draft, muted: video.muted, in: files)
                guard approved() else {
                    try? FileManager.default.removeItem(at: files.staging.appending(path: sealed.assetID.uuidString))
                    throw GroupService.Failure.conflict
                }
                _ = try await exchange.sendVideo(sealed, draft: metadata, reviewed: preflight, playback: playback,
                                                 retention: retention, expectedPolicy: policy)
                if active, videoReview === video {
                    video.submission = nil
                    review = nil
                    page = .chats
                    path = [.conversation(thread)]
                }
                await refresh()
                sync()
            } catch {
                guard active, videoReview === video else { return }
                if consuming {
                    video.submission = nil
                    review = nil
                }
                switch error {
                case VideoTransfer.Failure.unsupported:
                    if consuming { alert = VideoReview.CapabilityError.updateRequired.message(friend: friend?.groupName) }
                    else { video.capabilityError = .updateRequired }
                case Exchange.Failure.policyChanged, GroupService.Failure.conflict:
                    alert = "The recipients or chat timer changed. Review them before sending again."
                case is Pairing.Failure:
                    alert = "Check verification before sending a video."
                case VideoCaptureError.insufficientSpace, CocoaError.fileWriteOutOfSpace:
                    alert = VideoCaptureError.insufficientSpace.localizedDescription
                default:
                    alert = consuming ? "Couldn’t queue the video. Check storage and record a new video." :
                        "Couldn’t check video support. Check your connection and try again."
                }
                await refresh()
            }
        }
        video.submission = task
        await task.value
    }

    private nonisolated static func seal(_ source: VideoDraft, muted: Bool,
                                         in files: VideoFiles) async throws -> (SealedVideo, VideoMetadata) {
        defer { source.discard() }
        let draft = muted ? try await source.mutedCopy() : source
        defer { draft.discard() }
        try Task.checkCancellation()
        let metadata = VideoMetadata(quality: draft.quality, durationMS: draft.durationMS, hasAudio: draft.hasAudio)
        return (try files.sealRecording(file: draft.url, id: UUID()), metadata)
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
        case .text(let text):
            guard isViewing(thread), current.canSend, messageDraft?.text == text, messageDraft?.submission == nil,
                  let review = messageReview(for: expected.id), current.change(since: review) == nil else { return false }
            messageDraft?.submission = submission
        case .photo(let photo, _, _):
            guard draft?.photo.digest == photo.digest, current.canSend,
                  path.isEmpty || path.last == .capture(thread),
                  let photoReview, current.change(since: photoReview) == nil else { return false }
        case .timer:
            guard isViewing(thread), current.timerAudience == expected else { return false }
        }
        submissions += 1
        // Keep the submitted review intact on failure. Navigation can discard
        // it and start another draft with the very same text during the write.
        defer {
            submissions -= 1
            if messageDraft?.submission == submission { messageDraft?.submission = nil }
        }
        do {
            _ = try await exchange.sendGroup(content, expected: expected, access: current.access)
            switch content {
            case .text:
                if messageDraft?.submission == submission { messageDraft = nil }
            case .photo(let photo, _, _):
                if active, draft?.photo.digest == photo.digest {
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
            if active, let target = destination(for: expected.id), target.change(since: current) == nil {
                alert = "Couldn’t queue this send. Check verification and storage, then try again."
            }
            return false
        }
    }

    private func timerChangeMessage(for peer: UUID) -> String {
        guard let friend = friend(peer), friend.canSend else { return "Check verification before sending again." }
        return "The chat timer changed to \(friend.policy.duration.label). Review it before sending again."
    }

    func canReveal(_ item: ChatItem) -> Bool {
        isViewing(item.conversation) && viewer.canReveal(item)
    }

    func openPhoto(_ id: UUID, in thread: ConversationID, replacing replay: UUID? = nil) {
        guard case .photo = self.thread(for: thread).first(where: { $0.id == id })?.content else { return }
        openSnap(id, in: thread, replacing: replay)
    }

    func openSnap(_ id: UUID, in thread: ConversationID, replacing replay: UUID? = nil) {
        let generation = viewer.generation
        Task {
            guard isViewing(thread), generation == viewer.generation, !viewer.isOpening, !viewer.isPresenting,
                  let item = self.thread(for: thread).first(where: { $0.id == id }) else { return }
            do {
                switch item.content {
                case .photo: _ = try await viewer.open(id, now: wall(), replacing: replay)
                case .video: try await viewer.openVideo(id, now: wall(), replacing: replay)
                default: return
                }
            } catch {
                if generation == viewer.generation, isViewing(thread) { alert = "Couldn’t open this snap." }
            }
            await refresh()
        }
    }

    // The row can measure and decode during prefetch. It may only start a
    // countdown when its content bounds are visible and uncovered.
    @discardableResult
    func markSeen(_ id: UUID) async -> Bool {
        guard let thread = activeThread else { return false }
        do {
            guard try await viewer.markSeen(id, in: thread) else { return false }
            await refresh()
            return isViewing(thread)
        } catch {
            return false
        }
    }

    func deleteItem(_ id: UUID) async throws {
        let thread: ConversationID
        if let activeThread { thread = activeThread }
        else if active, case .verify(let peer) = path.last { thread = .direct(peer) }
        else { throw Viewer.Failure.unavailable }
        do { try await viewer.deleteItem(id, in: thread) }
        catch {
            // Restore the optimistically removed row if the vault couldn't commit.
            await refresh()
            throw error
        }
        await refresh()
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        viewer.setActive(value)
        if value {
            poll = Task {
                while !Task.isCancelled {
                    await refresh()
                    sync()
                    do { try await Task.sleep(for: .seconds(15)) } catch { break }
                }
            }
        } else {
            threadAccess = nil
            captureAccess = nil
            destinations = [:]
            photoReview = nil
            messageDraft = nil
            poll?.cancel()
            syncing?.cancel()
            syncing = nil
            needsSync = false
            captureID = nil
            review = nil
            camera.stop()
        }
    }

    func refresh() async {
        let destination = activeThread, generation = viewer.generation, now = wall()
        let groupID = active ? path.last?.groupID : nil
        let reply = directCapture
        let mainReview = active && path.isEmpty && review != nil ? camera.generation : nil
        do {
            let (next, thread, targets, deadline, progress, grant) = try await pairing.vault.transaction { state, vault in
                let deadline = state.sweepPhotos(at: now)
                let thread = destination.flatMap { VerifiedThread(for: $0, state: state, vault: vault) }
                // Keep these rosters off the Chats list. The main camera
                // needs the displayed choices only while reviewing a snap.
                var targets: [UUID: GroupDestination] = [:]
                if let groupID {
                    targets[groupID] = GroupDestination(groupID, state: state, vault: vault)
                } else if mainReview != nil {
                    for id in state.groups.keys where state.groups[id]?.active == true {
                        targets[id] = GroupDestination(id, state: state, vault: vault)
                    }
                }
                var progress: [UUID: String] = [:]
                for item in thread?.items ?? [] {
                    guard let transfer = state.videoOutbox[item.id], let parts = state.videoAssets[item.id]?.parts
                    else { continue }
                    if transfer.retry.after > 0 {
                        progress[item.id] = "Upload paused. Mirage will retry automatically."
                    } else if transfer.submitted || transfer.lastPart == parts.indices.last {
                        progress[item.id] = "Finishing upload…"
                    } else {
                        progress[item.id] = "Uploading · \((transfer.lastPart ?? -1) + 1) of \(parts.count) parts"
                    }
                }
                let grant = reply.flatMap { state.canTransferVideo(to: $0) ? vault.viewingAccess(for: $0) : nil }
                return (Inbox(state), thread, targets, deadline, progress, grant)
            }
            guard generation == viewer.generation, destination == activeThread, reply == directCapture else { return }
            viewer.update(thread, deadline: deadline)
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
            if !path.isEmpty || mainReview == (review == nil ? nil : camera.generation) {
                destinations = targets
                if let review = frozenPhotoReview, !stillOwns(review) { abandonGroupCapture() }
            }
            if let review = messageDraft?.review {
                if !stillOwns(review) { messageDraft = nil }
            } else if messageDraft?.access.isValid == false { messageDraft = nil }
            inbox = next
            if reply != nil {
                if videoReview != nil, grant == nil || captureAccess !== grant { path.removeLast() }
                else { captureAccess = grant }
            }
            if !loaded { alert = nil }
            loaded = true
        } catch {
            guard generation == viewer.generation else { return }
            threadAccess = nil
            destinations = [:]
            videoReview?.stop()
            // Hide group drafts until the vault can authenticate the author.
            // Preserve both original reviews so a retry cannot change targets.
            if messageDraft?.review == nil { messageDraft = nil }
            viewer.leaveConversation()
            if active { alert = "Unlock this iPhone and check available storage, then try again." }
        }
    }

    func sync() {
        guard active, inbox.card != nil else { return }
        if syncing != nil {
            needsSync = true
            return
        }
        syncing = Task {
            repeat {
                needsSync = false
                do {
                    if try await exchange.sync(now: Date()) { needsSync = true }
                    offline = false
                } catch { if !Task.isCancelled { offline = true } }
                guard !Task.isCancelled else { return }
                await refresh()
                guard !Task.isCancelled else { return }
            } while needsSync
            syncing = nil
        }
    }
}
