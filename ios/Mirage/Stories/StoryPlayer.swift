import AVFoundation
import Observation
import Synchronization
import UIKit

/// What the player needs to show one story.
private struct StorySource: Sendable {
    let video: SealedVideo
    let root: URL
    let metadata: VideoMetadata?
    /// Ends with the friendship or a changed safety number. Your own have none.
    let access: ViewingAccess?
}

private extension Vault {
    func storySource(_ reference: ItemReference, now: Date) throws -> StorySource {
        try inspect { state, vault in
            guard let story = state.story(reference), story.ends > now, state.canWatch(story),
                  state.videoAssets[story.asset] == story.manifest else { throw Viewer.Failure.unavailable }
            let mine = story.author == state.account?.card.id
            return StorySource(video: story.sealed, root: try vault.videoFiles.committed, metadata: story.content.metadata,
                               access: mine ? nil : vault.viewingAccess(for: .direct(story.author)))
        }
    }
}

/// Plays one person's stories, one after the other. They stay until their day is over, so unlike the
/// viewer of snaps it spends nothing.
@MainActor @Observable
final class StoryPlayer: NSObject {
    enum Pause { case finger, typing, sheet }

    /// How long a photo stays.
    @ObservationIgnored var photoTime = Duration.seconds(6)
    /// A loaded video that shows nothing for this long can't play.
    @ObservationIgnored var frameTimeout = Duration.seconds(10)
    /// Something of a friend's story was on the screen, and the vault knows.
    @ObservationIgnored var noted: (() -> Void)?

    private let exchange: Exchange
    private let vault: Vault
    private let wall: () -> Date

    private(set) var isOpen = false
    /// Also while its screen is still closing.
    var isOnScreen = false
    /// Kept until the screen has closed, so that it doesn't turn black before.
    private(set) var reel: StoryShelf.Reel?
    private(set) var index = 0
    private(set) var image: CGImage?
    private(set) var video: VideoPlayer?
    /// The story itself is on the screen, not just its small picture.
    private(set) var visible = false
    private(set) var failed = false
    private(set) var loaded = 0.0

    /// Changes each time something is shown, even if it is the same story again.
    private(set) var turn = UUID()
    private var access: ViewingAccess?
    private var pauses: Set<Pause> = []
    private var spent = Duration.zero
    private var since: ContinuousClock.Instant?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var ahead: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var end: Task<Void, Never>?
    /// For callbacks that must not wait for the main actor.
    private nonisolated let sounding = Mutex<(access: ViewingAccess?, player: VideoPlayer)?>(nil)

    var item: StoryShelf.Item? { reel.flatMap { $0.items.indices.contains(index) ? $0.items[index] : nil } }
    var isPaused: Bool { !pauses.isEmpty }

    init(exchange: Exchange, vault: Vault, wall: @escaping () -> Date = Date.init) {
        self.exchange = exchange
        self.vault = vault
        self.wall = wall
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(revoked), name: ViewingAccess.revoked, object: nil)
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereLostNotification,
                     AVAudioSession.routeChangeNotification] {
            center.addObserver(self, selector: #selector(audioEvent), name: name, object: nil)
        }
    }

    @objc nonisolated private func revoked(_ note: Notification) {
        guard let access = note.object as? ViewingAccess else { return }
        if let active = sounding.withLock({ $0 }), active.access === access { active.player.silence() }
        Task { @MainActor [weak self] in if self?.access === access { self?.clear() } }
    }

    @objc nonisolated private func audioEvent(_ note: Notification) {
        if note.name == AVAudioSession.routeChangeNotification {
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue || VideoPlayer.usesAirPlay else { return }
        }
        guard let player = sounding.withLock({ $0?.player }) else { return }
        player.silence()
        Task { @MainActor [weak self] in if self?.video === player { self?.close() } }
    }

    // MARK: Moving

    func open(_ reel: StoryShelf.Reel) {
        guard !isOpen else { return }
        clear()
        self.reel = reel
        isOpen = true
        show(reel.start)
    }

    func forward() {
        guard isOpen, let reel else { return }
        if index + 1 < reel.items.count { show(index + 1) } else { close() }
    }

    /// To the one before. The first one starts again.
    func back() {
        guard isOpen else { return }
        show(max(0, index - 1))
    }

    func retry() {
        if isOpen, failed { show(index) }
    }

    /// The picture stays while the screen closes. `clear` follows.
    func close() {
        guard isOpen else { return }
        isOpen = false
        halt()
        sounding.withLock { $0 = nil }
        video?.stop()
        for task in [loading, ahead, end, timer] { task?.cancel() }
    }

    /// Nothing of it is left on the screen or in memory.
    func clear() {
        close()
        stop()
        reel = nil
        index = 0
        pauses = []
    }

    /// What the vault says now. The story on the screen ends with its copy.
    func update(_ shelf: StoryShelf) {
        guard isOpen, let reel, let item else { return }
        guard let next = shelf.reel(of: reel.author), let place = next.items.firstIndex(where: { $0.id == item.id })
        else { return clear() }
        if next != reel { self.reel = next }
        index = place
    }

    func pause(_ reason: Pause) {
        guard isOpen, pauses.insert(reason).inserted else { return }
        halt()
    }

    func resume(_ reason: Pause) {
        guard pauses.remove(reason) != nil, pauses.isEmpty else { return }
        run()
    }

    /// How much of the current one is over.
    func progress(at now: ContinuousClock.Instant = .now) -> Double {
        guard visible, let item else { return 0 }
        if !item.isPhoto { return video?.progress ?? 1 }
        return min(1, (spent + (since.map { now - $0 } ?? .zero)) / photoTime)
    }

    // MARK: Showing

    private func stop() {
        halt()
        for task in [loading, ahead, end, timer] { task?.cancel() }
        turn = UUID()
        sounding.withLock { $0 = nil }
        video?.stop()
        video = nil
        image = nil
        access = nil
        visible = false
        failed = false
        loaded = 0
        spent = .zero
    }

    private func show(_ next: Int) {
        stop()
        index = next
        guard let item else { return }
        let turn = turn
        end = after(.seconds(max(0, item.ends.timeIntervalSince(wall())))) { $0.clear() }
        loading = Task { [weak self, exchange, vault, wall] in
            do {
                try await exchange.loadStory(item.id, now: wall()) { part in
                    Task { @MainActor in if self?.turn == turn { self?.loaded = part } }
                }
                let source = try await vault.storySource(item.id, now: wall())
                if source.metadata == nil {
                    let picture = try await Self.picture(source)
                    guard let self, self.turn == turn, isOpen, source.access?.isValid != false else { return }
                    access = source.access
                    image = picture
                } else {
                    guard let self, self.turn == turn, isOpen else { return }
                    try play(source, turn: turn)
                }
            } catch {
                if let self, self.turn == turn, isOpen, !Task.isCancelled { failed = true }
            }
        }
    }

    private nonisolated static func picture(_ source: StorySource) async throws -> CGImage {
        try PhotoCodec.picture(from: VideoParts.read(source.video, in: source.root, limit: PhotoCodec.maximumJPEGBytes))
    }

    private func play(_ source: StorySource, turn: UUID) throws {
        guard let metadata = source.metadata, source.access?.isValid != false, !VideoPlayer.usesAirPlay
        else { throw Viewer.Failure.unavailable }
        let player = try VideoPlayer(video: source.video, root: source.root, metadata: metadata, playback: .once,
                                     read: VideoParts.read, authorized: { [weak self] in
                                         self?.turn == turn && self?.isOpen == true && source.access?.isValid != false
                                     }) { [weak self] player, failed in
            guard let self, video === player, isOpen else { return }
            if failed || !visible { self.failed = true } else { forward() }
        }
        player.isPaused = isPaused
        player.onFirstFrame = { [weak self] in self?.appeared(turn) }
        access = source.access
        sounding.withLock { $0 = (source.access, player) }
        video = player
        timer = after(frameTimeout) { if !$0.visible { $0.failed = true } }
    }

    /// The view shows the photo now.
    func didDisplay() {
        if image != nil { appeared(turn) }
    }

    private func appeared(_ turn: UUID) {
        guard self.turn == turn, isOpen, !visible, let item, let reel else { return }
        timer?.cancel()
        visible = true
        run()
        if !item.seen {
            Task { [vault, noted, now = Int64(wall().timeIntervalSince1970 * 1000)] in
                try? await vault.transaction { $0.noteStorySeen(item.id, now: now) }
                noted?()
            }
        }
        // The next one can start at once then.
        if index + 1 < reel.items.count {
            ahead = Task { [exchange, wall, next = reel.items[index + 1].id] in
                try? await exchange.loadStory(next, now: wall(), ahead: true)
            }
        }
    }

    // MARK: Time

    /// Waits, then acts on the story that is on the screen now, unless it was cancelled or another one has
    /// come since. A sleep that has just ended can't be cancelled any more, so ask again after it.
    private func after(_ time: Duration, _ act: @escaping @MainActor (StoryPlayer) -> Void) -> Task<Void, Never> {
        Task { [weak self, turn] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled, let self, self.turn == turn else { return }
            act(self)
        }
    }

    private func run() {
        guard isOpen, visible, !isPaused else { return }
        if let video {
            video.isPaused = false
        } else if image != nil, since == nil {
            since = .now
            // Whoever listens to VoiceOver decides when to go on.
            guard !UIAccessibility.isVoiceOverRunning else { return }
            timer = after(photoTime - spent) { $0.forward() }
        }
    }

    private func halt() {
        video?.isPaused = true
        guard let since else { return }
        spent += .now - since
        self.since = nil
        timer?.cancel()
    }
}
