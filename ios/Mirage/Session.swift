import SwiftUI

struct Friend: Identifiable, Sendable {
    let card: Card
    let name: String
    let groupName: String
    let changed: Bool
    let verified: Bool
    let waiting: Bool
    let policy: ChatPolicy
    var id: UUID { card.id }

    var state: String {
        if changed { return "Identity changed" }
        if verified { return "Verified" }
        return waiting ? "Waiting for verification" : "Verify identity"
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
    let pendingInvite: Bool
    let friends: [Friend]
    let groups: [GroupSummary]
    let groupCapacity: Int?
    let creatingGroups: [String]

    init(_ state: LocalState) {
        pendingInvite = state.account?.invite != nil
        card = pendingInvite ? nil : state.account?.card
        var visible: [ConversationID: [ChatItem]] = [:]
        var blocked: [ConversationID: [BlockedCopy]] = [:]
        for item in state.history.values {
            if state.canView(item) {
                visible[item.conversation, default: []].append(item)
            } else {
                switch item.content {
                case .text, .photo(.saved, _):
                    blocked[item.conversation, default: []].append(BlockedCopy(id: item.id, sent: item.sent))
                case .setting, .photo: break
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
        friends = state.contacts.values.filter(\.isFriend).map {
            Friend(card: $0.card, name: state.friendNames?[$0.card.id] ?? String($0.card.id.uuidString.prefix(8)),
                   groupName: groupNames[$0.card.id] ?? "Member",
                   changed: $0.changed, verified: $0.canSend, waiting: $0.localVerified && !$0.canSend,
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
            if page != .camera && oldValue == .camera { camera.stop() }
        }
    }
    var path: [Screen] = [] {
        didSet {
            if path != oldValue {
                if let thread = messageDraft?.thread {
                    let sameGroup = messageDraft?.review.map { path.last?.groupID == $0.id } == true
                    if path.first != .conversation(thread) ||
                        (!sameGroup && path != [.conversation(thread)] && path != [.conversation(thread), .capture(thread)]) {
                        messageDraft = nil
                    }
                }
                photoReview = nil
                threadAccess = nil
                viewer.leaveConversation()
                camera.stop()
                draft = nil
                destinations = destinations.filter { $0.key == path.last?.groupID }
                if active, activeThread != nil || path.last?.groupID != nil { Task { await refresh() } }
            }
        }
    }
    var draft: Draft? {
        didSet {
            if draft != nil { camera.stop() }
            if path.isEmpty, draft == nil {
                photoReview = nil
                destinations = [:]
            }
        }
    }
    var inbox = Inbox(LocalState())
    private var destinations: [UUID: GroupDestination] = [:]
    private var frozenPhotoReview: GroupDestination?
    var photoReview: GroupDestination? {
        get {
            guard let review = frozenPhotoReview, destination(for: review.id) != nil else { return nil }
            return review
        }
        set { frozenPhotoReview = newValue }
    }

    var canReviewPhoto: Bool {
        guard active, draft != nil else { return false }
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
    private struct MessageDraft {
        let thread: ConversationID
        let access: ViewingAccess
        var review: GroupDestination?
        var text: String
        var submission: UUID?
    }
    private var messageDraft: MessageDraft?

    init(vault: Vault, relay: Relay, camera: Camera, wall: @escaping () -> Date = Date.init) {
        self.camera = camera
        self.wall = wall
        pairing = Pairing(vault: vault, relay: relay)
        groups = GroupService(vault: vault, relay: relay)
        exchange = Exchange(vault: vault, relay: relay)
        viewer = Viewer(vault: vault, wall: wall, monotonic: { .now })
        viewer.refreshSession = { [weak self] in await self?.refresh() }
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
            guard friend(peer)?.verified == true else { return }
            path.append(.capture(thread))
        case .group(let id):
            guard isViewing(thread), let target = destination(for: id), target.canSend else { return }
            path.append(.capture(thread))
            photoReview = target
        }
    }

    // Ownership can change while the camera or image preparation is suspended.
    // A temporarily unavailable review is still bound, but cannot be displayed.
    func finishCapture(_ photo: Draft, generation: UUID) {
        guard active, draft == nil, camera.generation == generation else { return }
        if case .capture(let thread) = path.last {
            if case .group(let id) = thread, frozenPhotoReview?.id != id {
                abandonGroupCapture()
                return
            }
        } else if !path.isEmpty || page != .camera { return }
        draft = photo
    }

    private func abandonGroupCapture() {
        if case .capture(.group) = path.last {
            // Leaving stops the camera and invalidates its pending generation.
            path.removeLast()
        } else {
            photoReview = nil
            draft = nil
        }
        alert = "Your group membership changed. Check the chat before taking a new photo."
    }

    private var activeThread: ConversationID? {
        guard active, case .conversation(let thread) = path.last else { return nil }
        return thread
    }

    func isViewing(_ peer: UUID) -> Bool { isViewing(.direct(peer)) }

    func isViewing(_ thread: ConversationID) -> Bool {
        guard activeThread == thread, threadAccess?.isValid == true else { return false }
        if case .direct(let peer) = thread { return friend(peer)?.verified == true }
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
        guard active, let photo = draft?.photo, friend(peer)?.verified == true else { return }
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
        // Keep the submitted review intact on failure. Navigation can discard
        // it and start another draft with the very same text during the write.
        defer {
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
        guard let friend = friend(peer), friend.verified else { return "Check verification before sending again." }
        return "The chat timer changed to \(friend.policy.duration.label). Review it before sending again."
    }

    func canReveal(_ item: ChatItem) -> Bool {
        isViewing(item.conversation) && viewer.canReveal(item)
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
            destinations = [:]
            photoReview = nil
            messageDraft = nil
            poll?.cancel()
            syncing?.cancel()
            syncing = nil
            needsSync = false
            draft = nil
            camera.stop()
        }
    }

    func refresh() async {
        let destination = activeThread, generation = viewer.generation, now = wall()
        let groupID = active ? path.last?.groupID : nil
        let mainReview = active && path.isEmpty ? draft?.photo.digest : nil
        do {
            let (next, thread, targets, deadline) = try await pairing.vault.transaction { state, vault in
                let deadline = state.sweepPhotos(at: now)
                let thread = destination.flatMap { VerifiedThread(for: $0, state: state, vault: vault) }
                // Keep these rosters off the Chats list. The main camera
                // needs the displayed choices only while reviewing a photo.
                var targets: [UUID: GroupDestination] = [:]
                if let groupID {
                    targets[groupID] = GroupDestination(groupID, state: state, vault: vault)
                } else if mainReview != nil {
                    for id in state.groups.keys where state.groups[id]?.active == true {
                        targets[id] = GroupDestination(id, state: state, vault: vault)
                    }
                }
                return (Inbox(state), thread, targets, deadline)
            }
            guard generation == viewer.generation, destination == activeThread else { return }
            viewer.update(thread, deadline: deadline)
            threadAccess = thread?.access
            // A successful refresh can restore a hidden draft only to its
            // original author, in that same period of active membership.
            func stillOwns(_ review: GroupDestination) -> Bool {
                guard let card = next.card, review.details.members.contains(where: { $0.isMe && $0.id == card.id }),
                      let author = review.roster.member(card.id), author.card == card,
                      let target = targets[review.id], target.details.active else { return false }
                return target.roster.member(card.id) == author
            }
            if !path.isEmpty || mainReview == draft?.photo.digest {
                destinations = targets
                if let review = frozenPhotoReview, !stillOwns(review) { abandonGroupCapture() }
            }
            if let review = messageDraft?.review {
                if !stillOwns(review) { messageDraft = nil }
            } else if messageDraft?.access.isValid == false { messageDraft = nil }
            inbox = next
            loaded = true
        } catch {
            guard generation == viewer.generation else { return }
            threadAccess = nil
            destinations = [:]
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
                    try await exchange.sync(now: Date())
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
