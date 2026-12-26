import AVFoundation
import Observation
import Synchronization
import UIKit

// Keep the identity of the authenticated opening through display. The vault
// may have withdrawn access or removed the copy while a frame was in flight.
private struct DisplayReceipt: Sendable {
    let id: UUID
    let thread: ConversationID
    let token: UUID
    let access: ViewingAccess

    init?(_ item: ChatItem, access: ViewingAccess) {
        guard !item.outgoing, item.openNotified != true, let token = item.openToken else { return nil }
        self.id = item.id
        self.thread = item.conversation
        self.token = token
        self.access = access
    }

    func record(in vault: Vault, at now: Date) async {
        try? await vault.transaction { state, vault in
            try Task.checkCancellation()
            guard access.isValid, vault.viewingAccess(for: thread) === access,
                  let item = state.history[id], item.conversation == thread,
                  item.openToken == token, item.openNotified != true else { throw Viewer.Failure.unavailable }
            state.noteSnapDisplayed(id, at: now)
        }
    }
}

private struct Presentation: Sendable {
    let thread: ConversationID
    let access: ViewingAccess
    let image: CGImage
    let seconds: Int?
    let seenAt: Date?
    let deadline: Date?
    let temporaryExpiry: Date?
    let replay: SealedPhoto?
    let receipt: DisplayReceipt?
}

/// Ends when the app loses the focus. The vault asks right before it counts something as opened or read, and that can be
/// a while after the tap.
private final class Focus: Sendable {
    private let lost = Mutex(false)
    func end() { lost.withLock { $0 = true } }
    func check() throws { if lost.withLock({ $0 }) { throw Viewer.Failure.unavailable } }
}

// The spend transaction unlinks the committed ciphertext. Retain protected
// links only for this opening and its optional replay. A failed transaction
// releases them too, and normal vault recovery sweeps them after a crash.
private final class VideoGrant: Sendable {
    let access: ViewingAccess
    let audioGeneration: UUID
    let item: ChatItem
    let video: SealedVideo
    let root: URL
    let metadata: VideoMetadata
    let playback: VideoPlayback
    private let temporary: URL?

    init(access: ViewingAccess, audioGeneration: UUID, item: ChatItem, descriptor: VideoDescriptor, files: VideoFiles) throws {
        self.access = access
        self.audioGeneration = audioGeneration
        self.item = item
        video = SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: item.id)
        metadata = VideoMetadata(descriptor)
        playback = descriptor.playback
        if descriptor.retention == .saved {
            root = files.committed
            temporary = nil
            return
        }
        root = files.viewing
        let source = files.committed.appending(path: item.id.uuidString)
        let target = root.appending(path: item.id.uuidString)
        try ProtectedFiles.requireDirectory(source)
        try ProtectedFiles.create(target)
        do {
            for index in descriptor.manifest.parts.indices {
                try Task.checkCancellation()
                let name = "\(index).part"
                let part = source.appending(path: name)
                guard try FileManager.default.attributesOfItem(atPath: part.path)[.type] as? FileAttributeType == .typeRegular,
                      link(part.path, target.appending(path: name).path) == 0 else { throw Viewer.Failure.unavailable }
            }
            temporary = target
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    deinit {
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
    }
}

extension VideoMetadata {
    init(_ descriptor: VideoDescriptor) {
        self.init(quality: descriptor.quality, durationMS: descriptor.durationMS, hasAudio: descriptor.hasAudio,
                  caption: descriptor.caption, drawing: descriptor.drawing)
    }
}

extension LocalState {
    func readablePhoto(_ id: UUID, at now: Date) throws -> (StoredPhoto, ChatItem) {
        guard let photo = inbox.first(where: { $0.id == id }), let item = history[id],
              item.available(at: now), canView(item) else { throw Viewer.Failure.unavailable }
        let snap = photo.snap
        let me = try enrolled().card.id
        guard !item.outgoing || snap.retention == .saved, item.issuedAt == snap.issuedAt,
              item.content == .photo(retention: snap.retention, seconds: snap.seconds), item.policy == snap.policy,
              snap.groupID == item.group?.groupID else { throw Viewer.Failure.unavailable }
        if let context = item.group {
            guard snap.senderID == context.sender.id, snap.recipientID == me,
                  snap.messageID == context.messageID else { throw Viewer.Failure.unavailable }
        } else {
            guard snap.senderID == (item.outgoing ? me : item.peer),
                  snap.recipientID == (item.outgoing ? item.peer : me) else { throw Viewer.Failure.unavailable }
        }
        return (photo, item)
    }
}

private extension Vault {
    func previewSource(_ id: UUID, in thread: ConversationID, access: ViewingAccess, now: Date) throws -> (SealedPhoto, Date?) {
        try inspect { state, vault in
            try Task.checkCancellation()
            let (photo, item) = try state.readablePhoto(id, at: now)
            let snap = photo.snap
            guard item.conversation == thread, access.isValid, vault.viewingAccess(for: thread) === access,
                  snap.retention == .saved, snap.seconds == nil else { throw Viewer.Failure.unavailable }
            let sealed = SealedPhoto(ciphertext: try vault.read(id), digest: snap.digest, key: snap.key)
            return (sealed, item.deadline)
        }
    }

    func framedVideo(_ id: UUID, in thread: ConversationID, access: ViewingAccess, now: Date) throws
        -> (video: SealedVideo, metadata: VideoMetadata, root: URL, deadline: Date?) {
        try inspect { state, vault in
            try Task.checkCancellation()
            guard access.isValid, vault.viewingAccess(for: thread) === access, let item = state.history[id],
                  item.showsFrame, let descriptor = state.video(for: id, in: thread, now: now), descriptor.retention == .saved
            else { throw Viewer.Failure.unavailable }
            return (SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: id),
                    VideoMetadata(descriptor), try vault.videoFiles.committed, item.deadline)
        }
    }

    func consume(_ id: UUID, now: Date, expected: ViewingAccess?, focus: Focus) throws -> Presentation {
        try transaction { state, vault in
            try Task.checkCancellation()
            let (photo, item) = try state.readablePhoto(id, at: now)
            // Only the legacy standalone DM viewer may open without a thread.
            guard expected != nil || item.group == nil else { throw Viewer.Failure.unavailable }
            let access = vault.viewingAccess(for: item.conversation)
            let snap = photo.snap
            guard expected == nil || expected === access else { throw Viewer.Failure.unavailable }
            let expiry = Date(timeIntervalSince1970: Double(snap.expiresAt) / 1000)
            guard snap.retention == .saved || now < expiry else { throw Viewer.Failure.unavailable }
            let sealed = SealedPhoto(ciphertext: try vault.read(id), digest: snap.digest, key: snap.key)
            let image = try PhotoCodec.render(sealed)
            try Task.checkCancellation()
            try focus.check()
            if snap.retention == .saved { state.markSeen(id, at: now) }
            else { state.spend(photo, at: now) }
            return Presentation(thread: item.conversation, access: access, image: image, seconds: snap.seconds, seenAt: state.history[id]?.seenAt,
                                deadline: snap.retention == .saved ? state.history[id]?.deadline : nil,
                                temporaryExpiry: snap.retention == .saved ? nil : expiry,
                                replay: snap.retention == .saved ? nil : sealed,
                                receipt: DisplayReceipt(item, access: access))
        }
    }
}

@MainActor @Observable
final class Viewer: NSObject {
    typealias Failure = ViewingFailure
    /// Why a snap left the screen.
    enum Ending {
        /// A tap, its timer or the end of the video.
        case finished
        /// The video couldn't play.
        case failed
        /// Something else took over the sound.
        case interrupted
        /// The X.
        case closed
        /// The app took it away: it was left, or the snap was deleted, expired or may not be seen any more.
        case removed
    }
    /// A second tap of a double tap must not close a snap that only just appeared.
    @ObservationIgnored var tapDelay = Duration.milliseconds(300)
    /// A video that gets no closer to its first frame for this long has failed.
    @ObservationIgnored var frameTimeout = Duration.seconds(10)
    @ObservationIgnored var usesAirPlay: @Sendable () -> Bool = { VideoPlayer.usesAirPlay }

    private let vault: Vault
    private let wall: () -> Date
    private let monotonic: () -> ContinuousClock.Instant
    private let readVideo: VideoResourceLoader.Read
    private var active = true
    private var focus = Focus()
    /// Changes when the chat is left or the app loses the focus, and when something in the chat is deleted: whoever read
    /// the vault before that must not bring it back.
    private(set) var generation = UUID()
    /// Changes when the chat is left. A picture in it stays good for as long as it doesn't, also while something
    /// else is deleted.
    private(set) var visit = UUID()
    /// Changes when unused replays end, with the chat or with the app. What was spent before that has none.
    private var stay = UUID()
    private var conversation: VerifiedThread?
    private var current: (id: UUID, access: ViewingAccess, image: CGImage, deadline: Date?, receipt: DisplayReceipt?)?
    private var seconds: Int?
    private var endsAt: ContinuousClock.Instant?
    private enum Replay {
        case photo(SealedPhoto, Int?)
        case video(VideoGrant)
    }
    private struct Pending {
        let thread: ConversationID
        let access: ViewingAccess
        let expiry: Date
        let media: Replay
    }
    /// Every limited snap viewed in one chat and not replayed yet.
    private var pending: [UUID: Pending] = [:]
    private var playing: (grant: VideoGrant, player: VideoPlayer)?
    // A route change or vault revocation can arrive while the main actor is
    // busy. Publish only the active output and token to those callbacks.
    private struct AudioState: Sendable {
        var generation = UUID()
        var active: (access: ViewingAccess, player: VideoPlayer)?
    }
    private nonisolated let audio = Mutex(AudioState())
    private var audioGeneration: UUID { audio.withLock { $0.generation } }
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored private var nextSweep: Date?
    /// With a session, it loads what this shows, and is asked to when something on screen ends.
    @ObservationIgnored var refreshSession: (() async -> Void)?
    /// The vault has ended a view, of a chat or of a group's page.
    @ObservationIgnored var accessEnded: (() -> Void)?
    /// Something appeared whose sender is told.
    @ObservationIgnored var receiptSaved: (() -> Void)?
    /// Called while what is on screen, if anything, is still there.
    @ObservationIgnored var closing: ((Ending) -> Void)?
    /// Also tells whether the snap had been visible.
    @ObservationIgnored var ended: ((Ending, Bool) -> Void)?
    /// Differs for every snap that comes on screen.
    private(set) var appearance = UUID()
    /// When it became visible. Nil until a video shows its first frame.
    private var appeared: ContinuousClock.Instant?

    var image: CGImage? {
        guard let current, current.access.isValid, current.deadline.map({ wall() < $0 }) ?? true else { return nil }
        return current.image
    }
    var video: VideoPlayer? {
        guard active, let playing, playing.grant.access.isValid, playing.grant.access === conversation?.access,
              playing.grant.audioGeneration == audioGeneration, playing.grant.item.available(at: wall()) else { return nil }
        return playing.player
    }
    /// A video is loading. Nobody has seen any of it yet.
    var isWaitingForFrame: Bool { playing != nil && appeared == nil }
    /// What was added to the video, once there is a picture under it.
    var marks: SnapMarks { isWaitingForFrame ? SnapMarks() : video?.marks ?? SnapMarks() }
    var isPresenting: Bool { image != nil || video != nil }
    /// The photo or video that is open.
    var shownID: UUID? { current?.id ?? playing?.grant.item.id }
    /// What is on screen, if it was sent into the chat.
    var savedItem: UUID? {
        guard isPresenting, let id = shownID,
              conversation?.items.first(where: { $0.id == id })?.savedKind != nil else { return nil }
        return id
    }
    private var opening: (id: UUID, request: UUID)?
    var isOpening: Bool { opening != nil }
    var replayIDs: Set<UUID> {
        guard current == nil, playing == nil, !isOpening else { return [] }
        let now = wall(), generation = audioGeneration
        return Set(pending.filter { _, replay in
            guard replay.access.isValid, now < replay.expiry else { return false }
            if case .video(let grant) = replay.media { return grant.audioGeneration == generation }
            return true
        }.keys)
    }

    convenience init(vault: Vault) {
        self.init(vault: vault, wall: Date.init, monotonic: { .now })
        refresh()
    }

    init(vault: Vault, wall: @escaping () -> Date, monotonic: @escaping () -> ContinuousClock.Instant,
         readVideo: @escaping VideoResourceLoader.Read = VideoParts.read) {
        self.vault = vault
        self.wall = wall
        self.monotonic = monotonic
        self.readVideo = readVideo
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(revoked), name: ViewingAccess.revoked, object: nil)
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereLostNotification,
                     AVAudioSession.routeChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(audioEvent), name: name, object: nil)
        }
        for (name, action) in [(UIApplication.willResignActiveNotification, #selector(interrupted)),
                               (UIApplication.protectedDataWillBecomeUnavailableNotification, #selector(leave))] {
            NotificationCenter.default.addObserver(self, selector: action, name: name, object: nil)
        }
    }

    deinit {
        // A mounted surface can outlive its owner during SwiftUI teardown.
        if let player = _playing?.player {
            player.silence()
            if Thread.isMainThread { MainActor.assumeIsolated { player.stop() } }
            else { Task { @MainActor in player.stop() } }
        }
        cleanup?.cancel()
        timer?.cancel()
    }

    @objc nonisolated private func revoked(_ note: Notification) {
        guard let access = note.object as? ViewingAccess else { return }
        let active = audio.withLock { $0.active }
        if active?.access === access { active?.player.silence() }
        Task { @MainActor [weak self] in self?.clearRevoked() }
    }

    private func clearRevoked() {
        if conversation?.access.isValid == false { leaveConversation() }
        pending = pending.filter { $0.value.access.isValid }
        if current?.access.isValid == false { dismiss() }
        accessEnded?()
    }

    @objc private func interrupted() { setActive(false) }

    @objc nonisolated private func audioEvent(_ note: Notification) {
        // Audio route changes can arrive on a background thread.
        if note.name == AVAudioSession.routeChangeNotification {
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                    VideoPlayer.usesAirPlay else { return }
        }
        let player = audio.withLock { state in
            state.generation = UUID()
            return state.active?.player
        }
        player?.silence()
        if Thread.isMainThread { MainActor.assumeIsolated { audioInterrupted() } }
        else { Task { @MainActor [weak self] in self?.audioInterrupted() } }
    }

    private func audioInterrupted() {
        if let playing, playing.grant.audioGeneration != audioGeneration { dismiss(.interrupted) }
        pending = pending.filter { _, replay in
            if case .video(let grant) = replay.media { return grant.audioGeneration == audioGeneration }
            return true
        }
    }

    func setActive(_ active: Bool) {
        self.active = active
        if active {
            focus = Focus()
            // A session loads everything on its return, and what is open ends in time from then on.
            if refreshSession == nil { refresh() }
        } else {
            focus.end()
            cleanup?.cancel()
            // Control Center or a banner is not leaving. The chat stays, and so does a replay that nobody used.
            dismiss()
            generation = UUID()
        }
    }

    /// The app is in the background or closing, or the phone is locking.
    @objc func leave() {
        setActive(false)
        leaveConversation()
    }

    func update(_ thread: VerifiedThread?, deadline: Date?) {
        checkTime()
        // Snaps opened from Chats can have left replays for a chat that is only now entered.
        if conversation?.access !== thread?.access {
            // While no chat is open, a read that is under way can't be of another one. It may be a newer refresh.
            if conversation == nil { dismiss() } else { leaveConversation() }
        }
        conversation = thread?.access.isValid == true ? thread : nil
        if let playing, conversation?.items.contains(where: { $0.id == playing.grant.item.id }) != true { dismiss() }
        if let conversation {
            pending = pending.filter { id, replay in
                guard replay.access === conversation.access else { return false }
                if case .video = replay.media { return conversation.items.contains { $0.id == id } }
                return true
            }
        }
        if active { schedule(deadline) }
    }

    /// For a load that had nothing to do with the open chat.
    func wake(at deadline: Date?) {
        checkTime()
        if active { schedule(deadline) }
    }

    func thread(for peer: UUID) -> [ChatItem] { thread(for: .direct(peer)) }

    func thread(for thread: ConversationID) -> [ChatItem] {
        guard let conversation, conversation.thread == thread, conversation.access.isValid else { return [] }
        let now = wall()
        return conversation.items.filter { $0.available(at: now) }
    }

    func policy(for peer: UUID) -> ChatPolicy { policy(for: .direct(peer)) }

    func policy(for thread: ConversationID) -> ChatPolicy {
        guard let conversation, conversation.thread == thread, conversation.access.isValid else { return .initial }
        return conversation.policy
    }

    func canReveal(_ item: ChatItem) -> Bool {
        guard let conversation, conversation.access.isValid, conversation.thread == item.conversation,
              item.available(at: wall()), conversation.items.contains(item) else { return false }
        return !item.isUnread || item.content == .setting || (item.group == nil && item.policy?.duration == .never)
    }

    func markSeen(_ id: UUID, peer: UUID) async throws -> Bool {
        try await markSeen(id, in: .direct(peer))
    }

    func markSeen(_ id: UUID, in thread: ConversationID) async throws -> Bool {
        guard active, current == nil, playing == nil, !isOpening, let access = conversation?.access,
              let item = self.thread(for: thread).first(where: { $0.id == id }),
              item.isUnread, item.inline else { return false }
        let now = wall(), focus = focus
        return try await vault.transaction { state, vault in
            try Task.checkCancellation()
            try focus.check()
            guard access.isValid, vault.viewingAccess(for: thread) === access,
                  state.history[id]?.conversation == thread else { return false }
            state.markSeen(id, at: now)
            return state.history[id]?.seenAt != nil
        }
    }

    func preview(_ id: UUID, peer: UUID,
                 decode: @Sendable (SealedPhoto) async throws -> CGImage = PhotoCodec.preview) async throws -> CGImage {
        try await preview(id, in: .direct(peer), decode: decode)
    }

    func preview(_ id: UUID, in thread: ConversationID,
                 decode: @Sendable (SealedPhoto) async throws -> CGImage = PhotoCodec.preview) async throws -> CGImage {
        guard let access = conversation?.access,
              self.thread(for: thread).contains(where: { $0.id == id && $0.content == .photo(retention: .saved, seconds: nil) })
        else { throw Failure.unavailable }
        let request = visit
        let (sealed, deadline) = try await vault.previewSource(id, in: thread, access: access, now: wall())
        guard request == visit, access.isValid else { throw Failure.unavailable }
        let image = try await decode(sealed)
        try Task.checkCancellation()
        guard request == visit, access.isValid, deadline.map({ wall() < $0 }) ?? true,
              self.thread(for: thread).contains(where: { $0.id == id }) else { throw Failure.unavailable }
        return image
    }

    /// The first frame of a saved video you sent or have opened. It is decrypted and decoded in memory only.
    func frame(of id: UUID, in thread: ConversationID) async throws -> CGImage {
        guard let access = conversation?.access,
              self.thread(for: thread).contains(where: { $0.id == id && $0.showsFrame }) else { throw Failure.unavailable }
        let request = visit
        func current() -> Bool {
            request == visit && access.isValid && self.thread(for: thread).contains { $0.id == id }
        }
        let source = try await vault.framedVideo(id, in: thread, access: access, now: wall())
        guard current() else { throw Failure.unavailable }
        let loader = try VideoResourceLoader(video: source.video, root: source.root, read: readVideo,
                                             authorized: { [weak self] in
                                                 // The parts of a deleted video aren't read any further.
                                                 guard let self, visit == request, access.isValid else { return false }
                                                 return self.thread(for: thread).contains { $0.id == id }
                                             })
        defer { loader.cancel() }
        let asset = loader.makeAsset()
        _ = try await VideoPlayer.validate(asset, metadata: source.metadata, bytes: Int(loader.total))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 768, height: 768)
        let image = try await generator.image(at: .zero).image
        try Task.checkCancellation()
        guard current(), source.deadline.map({ wall() < $0 }) ?? true else { throw Failure.unavailable }
        return image
    }

    func open(_ id: UUID, now: Date) async throws -> CGImage {
        guard active, !isOpening, current == nil, playing == nil else { throw Failure.unavailable }
        if refreshSession != nil, conversation?.access.isValid != true { throw Failure.unavailable }
        if let conversation, !thread(for: conversation.thread).contains(where: { $0.id == id }) {
            throw Failure.unavailable
        }
        let request = UUID()
        opening = (id, request)
        defer { if opening?.request == request { opening = nil } }
        let stay = stay
        let view = try await vault.consume(id, now: now, expected: conversation?.access, focus: focus)
        // Before anything else: the focus can have gone since the vault asked for it, and then nobody has seen it yet.
        if let sealed = view.replay, let expiry = view.temporaryExpiry {
            hold(id, Pending(thread: view.thread, access: view.access, expiry: expiry, media: .photo(sealed, view.seconds)), since: stay)
        }
        // Cancelling is too late now. Only `dismiss`, as when the app is left, still hides it.
        guard active, opening?.request == request, view.access.isValid,
              (view.deadline ?? view.temporaryExpiry).map({ wall() < $0 }) ?? true else {
            throw Failure.spent
        }
        let deadline = view.deadline ?? temporaryDeadline(view.temporaryExpiry)
        current = (id, view.access, view.image, deadline, view.receipt)
        seconds = view.seconds
        appear()
        if let index = conversation?.items.firstIndex(where: { $0.id == id }) {
            conversation?.items[index].seenAt = view.seenAt
        }
        if let deadline { schedule(min(nextSweep ?? deadline, deadline)) }
        return view.image
    }

    func openVideo(_ id: UUID, now: Date) async throws {
        checkTime()
        guard active, !isOpening, current == nil, playing == nil, let thread = conversation?.thread,
              let access = conversation?.access, self.thread(for: thread).contains(where: { $0.id == id })
        else { throw Failure.unavailable }
        let usesAirPlay = usesAirPlay
        guard !usesAirPlay() else { throw Failure.unavailable }
        let request = UUID(), audioID = audioGeneration, focus = focus, stay = stay
        opening = (id, request)
        defer { if opening?.request == request { opening = nil } }
        let grant = try await vault.transaction { state, vault in
            try Task.checkCancellation()
            guard access.isValid, vault.viewingAccess(for: thread) === access, !usesAirPlay()
            else { throw Failure.unavailable }
            let (descriptor, item) = try state.consumeVideo(id, in: thread, now: now)
            try focus.check()
            return try VideoGrant(access: access, audioGeneration: audioID, item: item,
                                  descriptor: descriptor, files: vault.videoFiles)
        }
        if case .video(.replay, _, _) = grant.item.content, let expiry = grant.item.temporaryExpiry {
            hold(id, Pending(thread: thread, access: access, expiry: expiry, media: .video(grant)), since: stay)
        }
        guard opening?.request == request else { throw Failure.spent }
        do { try present(grant) } catch {
            pending[id] = nil
            throw Failure.spent
        }
        if let index = conversation?.items.firstIndex(where: { $0.id == id }) {
            conversation?.items[index].seenAt = grant.item.seenAt
        }
    }

    private func hold(_ id: UUID, _ replay: Pending, since stay: UUID) {
        guard stay == self.stay, replay.access.isValid, wall() < replay.expiry else { return }
        dropReplays(outside: replay.thread)
        pending[id] = replay
    }

    /// Replays belong to one chat.
    func dropReplays(outside thread: ConversationID) {
        pending = pending.filter { $0.value.thread == thread }
    }

    func replayVideo(_ id: UUID) throws {
        checkTime()
        guard active, replayIDs.contains(id), !usesAirPlay(), case let .video(grant) = pending[id]?.media else { throw Failure.unavailable }
        pending[id] = nil
        try present(grant, replay: true)
    }

    private func present(_ grant: VideoGrant, replay: Bool = false) throws {
        guard active, grant.access === conversation?.access, grant.access.isValid, grant.audioGeneration == audioGeneration,
              grant.item.available(at: wall()) else { throw Failure.unavailable }
        let player = try VideoPlayer(video: grant.video, root: grant.root, metadata: grant.metadata,
                                     playback: grant.playback, read: readVideo,
                                     authorized: { [weak self, weak grant] in
                                         self?.playing?.grant === grant && self?.video != nil
                                     }) { [weak self] player, failed in
            self?.playbackEnded(player, failed: failed)
        }
        let receipt = replay ? nil : DisplayReceipt(grant.item, access: grant.access)
        player.onFirstFrame = { [weak self, weak player] in
            guard let self, let player, playing?.player === player else { return }
            appeared = monotonic()
            timer?.cancel()
            if let receipt { recordDisplay(receipt) }
        }
        audio.withLock { $0.active = (grant.access, player) }
        playing = (grant, player)
        appearance = UUID()
        appeared = nil
        player.loader.onProgress = { [weak self, weak player] in
            if let player { self?.awaitFrame(of: player) }
        }
        awaitFrame(of: player)
        schedule(nextSweep)
    }

    /// Starts the wait again after each sign of progress.
    private func awaitFrame(of player: VideoPlayer) {
        guard playing?.player === player, isWaitingForFrame else { return }
        timer?.cancel()
        timer = Task { [weak self, weak player, frameTimeout] in
            do { try await Task.sleep(for: frameTimeout) } catch { return }
            if let self, let player, isWaitingForFrame { playbackEnded(player, failed: true) }
        }
    }

    private func playbackEnded(_ player: VideoPlayer, failed: Bool) {
        guard let playing, playing.player === player else { return }
        if failed { pending[playing.grant.item.id] = nil }
        let ending: Ending = if video != nil { failed || isWaitingForFrame ? .failed : .finished }
            else if playing.grant.audioGeneration != audioGeneration { .interrupted }
            // Without the right to show it, it did not end by itself.
            else { failed ? .removed : .finished }
        dismiss(ending)
    }

    private func temporaryDeadline(_ expiry: Date?) -> Date? {
        guard case .group = conversation?.thread else { return nil }
        return expiry
    }

    // Only the revealed Image in an uncovered, visible row calls this.
    func didDisplayInline(_ item: ChatItem) async {
        guard active, !isOpening, !isPresenting, item.content == .photo(retention: .saved, seconds: nil),
              item.seenAt != nil, canReveal(item), let access = conversation?.access,
              let receipt = DisplayReceipt(item, access: access) else { return }
        await receipt.record(in: vault, at: wall())
        receiptSaved?()
    }

    private func recordDisplay(_ receipt: DisplayReceipt) {
        guard active, !Task.isCancelled else { return }
        Task { [vault, receiptSaved, now = wall()] in
            await receipt.record(in: vault, at: now)
            receiptSaved?()
        }
    }

    func didDisplay() {
        guard image != nil, endsAt == nil else { return }
        if let receipt = current?.receipt {
            current?.receipt = nil
            recordDisplay(receipt)
        }
        guard let seconds else { return }
        let deadline = monotonic() + .seconds(seconds)
        endsAt = deadline
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.checkTime()
        }
    }

    private func appear() {
        appearance = UUID()
        appeared = monotonic()
    }

    func tap() {
        guard isPresenting, let appeared, monotonic() - appeared >= tapDelay else { return }
        dismiss(.finished)
    }

    func dismiss(_ ending: Ending = .removed) {
        closing?(ending)
        let shown = current != nil || playing != nil, visible = appeared != nil
        playing?.player.stop()
        audio.withLock { $0.active = nil }
        playing = nil
        appeared = nil
        opening = nil
        timer?.cancel()
        endsAt = nil
        current = nil
        dropExpiredReplays()
        if shown { ended?(ending, visible) }
    }

    private func dropExpiredReplays() {
        let now = wall()
        pending = pending.filter { now < $0.value.expiry }
    }

    func replay(_ id: UUID) throws -> CGImage {
        checkTime()
        guard active, replayIDs.contains(id), let pending = pending[id], case let .photo(sealed, seconds) = pending.media,
              refreshSession == nil || conversation?.access === pending.access
        else { throw Failure.unavailable }
        self.pending[id] = nil
        let decoded = try PhotoCodec.render(sealed)
        guard pending.access.isValid, wall() < pending.expiry else { throw Failure.unavailable }
        current = (id, pending.access, decoded, temporaryDeadline(pending.expiry), nil)
        self.seconds = seconds
        appear()
        return decoded
    }

    func leaveConversation(keepingReplays: Bool = false) {
        dismiss()
        generation = UUID()
        visit = UUID()
        conversation = nil
        if !keepingReplays {
            pending = [:]
            stay = UUID()
        }
    }

    func deleteSaved(_ id: UUID) async throws {
        try await deleteItem(id, savedOnly: true)
    }

    func deleteItem(_ id: UUID, in thread: ConversationID? = nil, savedOnly: Bool = false) async throws {
        if let thread, let conversation, conversation.thread != thread { throw Failure.unavailable }
        let scope = thread ?? conversation?.thread
        if current?.id == id || opening?.id == id || playing?.grant.item.id == id { dismiss() }
        if let index = conversation?.items.firstIndex(where: { $0.id == id }) {
            generation = UUID()
            conversation?.items.remove(at: index)
        }
        try await vault.transaction { state in
            guard let item = state.history[id],
                  scope.map({ item.conversation == $0 }) ?? (item.group == nil) else { throw Failure.unavailable }
            if let photo = state.inbox.first(where: { $0.id == id }), photo.snap.retention == .saved {
                state.spend(photo)
            } else if case .video(.saved, _, _) = item.content {
                state.removeVideo(assetID: id)
            } else if !savedOnly, case .text = item.content {
                state.history.removeValue(forKey: id)
            } else {
                throw Failure.unavailable
            }
        }
        if refreshSession == nil { refresh() }
    }

    private func checkTime() {
        if let endsAt, monotonic() >= endsAt { dismiss(.finished) }
        if let deadline = current?.deadline, wall() >= deadline { dismiss(.finished) }
        if let playing, video == nil {
            dismiss(!playing.grant.item.available(at: wall()) ? .finished
                    : playing.grant.audioGeneration != audioGeneration ? .interrupted : .removed)
        }
        dropExpiredReplays()
    }

    func sweep() async throws {
        checkTime()
        if let refreshSession {
            await refreshSession()
            return
        }
        let now = wall()
        let next = try await vault.transaction { $0.sweepPhotos(at: now) }
        guard active, !Task.isCancelled else { return }
        schedule(next)
    }

    private func schedule(_ next: Date?) {
        cleanup?.cancel()
        nextSweep = [next, playing?.grant.item.deadline, pending.values.map(\.expiry).min()].compactMap { $0 }.min()
        if let nextSweep { refresh(after: max(0.001, nextSweep.timeIntervalSince(wall()))) }
    }

    private func refresh(after delay: TimeInterval = 0) {
        cleanup?.cancel()
        cleanup = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                try await self?.sweep()
            } catch {
                if !Task.isCancelled { self?.refresh(after: 30) }
            }
        }
    }
}
