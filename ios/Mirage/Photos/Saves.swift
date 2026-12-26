import SwiftUI

/// The save the user asked for, one at a time, and what they see of it.
@MainActor @Observable
final class Saves {
    enum Request: Equatable {
        case review(SnapMarks)
        case item(UUID)
    }
    enum Question: Equatable {
        /// Before the first save.
        case first(Request)
        /// iOS doesn't let Mirage add anything.
        case settings
        /// The same, for a shot in review. It is kept while the user is in Settings.
        case settingsInReview

        var title: String {
            if case .first = self { return "Save to camera roll?" }
            return "Mirage doesn’t have access to save to your camera roll"
        }
        var message: String? {
            switch self {
            case .first: "The copy leaves Mirage. Chat timers won’t delete it, and iCloud Photos may upload it."
            case .settings, .settingsInReview: nil
            }
        }
    }
    enum Stop { case user, left, call, review, expired }

    @ObservationIgnored var library: PhotoLibrary = SystemPhotoLibrary()
    /// Leaves for Mirage’s page in Settings. False if iOS didn’t open it.
    @ObservationIgnored var showSettings: @MainActor () async -> Bool = {
        await UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
    }
    var question: Question?
    /// How much of a video is copied. Nil if nothing shows progress, and 1 once Photos has the copy.
    fileprivate(set) var progress: Double?
    /// From the tap on Save until iOS has answered, and for a video until its progress shows.
    fileprivate(set) var waiting = false
    /// From the tap on Open Settings until Mirage is left. The card stays, and takes no other tap.
    fileprivate(set) var opensSettings = false
    /// Briefly after each save.
    fileprivate(set) var saved: UUID?
    /// What that save was of. Nil for the shot in review.
    private var savedItem: UUID?
    fileprivate var task: Task<Void, Never>?
    /// Which save all of this is about. One that was let go of must not touch it.
    @ObservationIgnored fileprivate var current: UUID?
    @ObservationIgnored fileprivate var request: Request?
    /// Until then only questions were asked.
    @ObservationIgnored fileprivate var copying = false
    /// The app was inactive, so what is in review has to be checked again.
    @ObservationIgnored fileprivate var interrupted = false
    @ObservationIgnored fileprivate var stopped: Stop?
    /// What Photos did, while the vault can't store it.
    @ObservationIgnored fileprivate var unsettled: [(notice: UUID, saved: Bool)] = []

    var busy: Bool { task != nil }
    var showsCard: Bool { question != nil || progress != nil }
    /// Nothing behind the save takes a touch. Without a card that doesn't show, as most photos are done at once.
    var covers: Bool { showsCard || waiting }

    func stop(_ reason: Stop) {
        guard let task, stopped == nil else { return }
        stopped = reason
        task.cancel()
    }

    fileprivate func advance(to value: Double) {
        if let progress { self.progress = max(progress, value) }
    }

    /// Control Center, Siri or an alert, such as the question iOS asks. A copy goes on behind it.
    func appInactive() { interrupted = true }

    func leave() {
        question = nil
        opensSettings = false
        stop(.left)
        waiting = false
        // iOS may answer its question much later, or never. A copy ends by itself.
        if !copying { end() }
    }

    fileprivate func end() {
        waiting = false
        task = nil
        current = nil
        request = nil
    }

    /// A clip goes with its review. A photo is already in memory, so sending it doesn't lose the copy.
    func reviewedVideoEnded() { if case .review = request { stop(.review) } }

    /// At the end Photos has the copy, so it can't be taken back.
    func cancel() {
        if question != nil { if !opensSettings { question = nil } }
        else if let progress, progress < 1 { stop(.user) }
    }

    func showedSaved(_ id: UUID) { if saved == id { saved = nil } }

    fileprivate func finished(_ request: Request) {
        if case .item(let id) = request { savedItem = id } else { savedItem = nil }
        saved = UUID()
    }

    /// Whether the save button for this shows its checkmark. Nil is the shot in review.
    func confirms(_ item: UUID?) -> Bool { saved != nil && savedItem == item }
}

private enum SaveSource: Sendable {
    case photo(SealedPhoto, SnapMarks)
    case draft(VideoDraft, muted: Bool, SnapMarks)
    case video(SealedVideo, VideoMetadata)
}

private extension LocalState {
    /// Saving is not opening. Nothing is marked as seen, and no timer starts.
    func saveSource(_ item: ChatItem, vault: isolated Vault, at now: Date) throws -> SaveSource {
        switch item.savedKind {
        case .photo:
            let snap = try readablePhoto(item.id, at: now).0.snap
            return .photo(SealedPhoto(ciphertext: try vault.read(item.id), digest: snap.digest, key: snap.key), SnapMarks())
        case .video:
            var copy = self
            let (descriptor, _) = try copy.consumeVideo(item.id, in: item.conversation, now: now)
            return .video(SealedVideo(manifest: descriptor.manifest, key: descriptor.key, assetID: item.id),
                          VideoMetadata(descriptor))
        case nil: throw SaveNotice.Failure.unavailable
        }
    }
}

extension Session {
    /// The photo or video in review, with what was added to it and without sound if it is muted. It can
    /// still be sent.
    func saveReview() async {
        guard canSaveReview else { return }
        await save(.review(reviewMarks))
    }

    var canSaveReview: Bool {
        canReviewPhoto && !captionDraft.typing && !drawingDraft.active && videoReview?.submission == nil && !saves.busy
    }

    /// A photo or video that was sent into a chat.
    func saveItem(_ id: UUID) async { await save(.item(id)) }

    /// The user has read what saving means. Ask only once.
    func confirmFirstSave(_ request: Saves.Request) async {
        saves.question = nil
        await save(request, confirmed: true)
    }

    private static let saveFailed = "Couldn’t save to your camera roll. Please try again."
    private static let cannotSave = "This can’t be saved any more."

    /// Why this can't be saved, or nil if it can.
    private func refusal(_ support: SaveSupport, of item: ChatItem?) -> String? {
        let author = item?.author
        let member = author.flatMap { author in item?.group.flatMap { details(for: $0.groupID)?.name(author) } }
        let name = member ?? author.flatMap(friend)?.name ?? "your friend"
        switch support {
        case .ready: return nil
        case .needsUpdate: return "This can’t be saved until \(name) updates Mirage."
        case .sentBeforeUpdate: return "This is from before you and \(name) had both updated Mirage, so it can’t be saved."
        case .openedTooLate: return "This wasn’t opened within 30 days of being sent, so it can’t be saved."
        case .unavailable: return Self.cannotSave
        }
    }

    private func save(_ request: Saves.Request, confirmed: Bool = false) async {
        guard active, !saves.busy, saves.question == nil else { return }
        let id = UUID()
        saves.current = id
        saves.request = request
        saves.stopped = nil
        saves.interrupted = false
        saves.waiting = true
        let task = Task { await run(request, id: id, confirmed: confirmed) }
        saves.task = task
        await task.value
        if saves.current == id { saves.end() }
    }

    private func run(_ request: Saves.Request, id: UUID, confirmed: Bool) async {
        do {
            if confirmed { try await pairing.vault.transaction { $0.cameraRollExplained = true } }
            let (item, support, explained) = try await support(for: request)
            try Task.checkCancellation()
            if let refusal = refusal(support, of: item) {
                alert = refusal
                return
            }
            guard explained else {
                saves.question = .first(request)
                return
            }
            let allowed = await saves.library.authorize()
            try await returnedToMirage()
            guard allowed else {
                if case .review = request { saves.question = .settingsInReview }
                else { saves.question = .settings }
                return
            }
            try await copy(request)
            if active { saves.finished(request) } else { alert = "Saved to camera roll." }
        } catch {
            guard saves.current == id else { return }
            // Nothing is said if the user stopped it, or left before anything started.
            let started = saves.copying
            saves.copying = false
            switch (saves.stopped, error) {
            case (.user, _): break
            case (.left, _): if started { alert = "Saving stopped because you left Mirage. Nothing was saved." }
            case (.call, _): alert = "Saving stopped for a call. Nothing was saved."
            case (.review, _):
                // What closed the review may have its own reason.
                alert = [alert, "Saving stopped because the review closed. Nothing was saved."]
                    .compactMap(\.self).joined(separator: " ")
            case (.expired, _): alert = Self.cannotSave
            case (nil, _) where CameraRoll.isOutOfSpace(error):
                alert = "There isn’t enough free space on this iPhone to save this."
            case (nil, SaveNotice.Failure.unavailable), (nil, Viewer.Failure.unavailable), (nil, CameraRoll.Failure.notAllowed):
                alert = Self.cannotSave
            case (nil, _): alert = Self.saveFailed
            }
        }
        saves.copying = false
    }

    /// What is in review is stored before Settings opens. If it can't be, Settings doesn't open, and the review and its card
    /// stay. If the review has ended behind its card, there is nothing to store.
    func openSettings() async {
        guard active, let question = saves.question, !saves.opensSettings else { return }
        saves.opensSettings = true
        // If Settings doesn't open, the copy goes before the app is suspended.
        submissions += 1
        defer {
            saves.opensSettings = false
            submissions -= 1
        }
        let keeps = question == .settingsInReview
        if keeps, await !keepShot() {
            guard active, review == nil, saves.question == question else { return }
        }
        let opened = await saves.showSettings()
        saves.question = nil
        if keeps, !opened { await dropKeptShot() }
    }

    private func support(for request: Saves.Request) async throws -> (ChatItem?, SaveSupport, explained: Bool) {
        let now = wall()
        return try await pairing.vault.inspect { state, _ in
            let explained = state.cameraRollExplained == true
            guard case .item(let id) = request else { return (nil, .ready, explained) }
            guard let item = state.history[id] else { return (nil, .unavailable, explained) }
            return (item, state.saveSupport(for: item, at: now), explained)
        }
    }

    /// The question iOS asks makes the app inactive for a moment. Leaving the app cancels this.
    private func returnedToMirage() async throws {
        try Task.checkCancellation()
        while saves.interrupted {
            while !active { try await Task.sleep(for: .milliseconds(50)) }
            try Task.checkCancellation()
            saves.interrupted = false
            // A group's review comes back once the group has been checked.
            await refresh()
            try Task.checkCancellation()
        }
    }

    private func copy(_ request: Saves.Request) async throws {
        saves.copying = true
        let source: SaveSource, access: ViewingAccess?
        var record: SaveRecord?, deadline: Date?
        switch request {
        case .review(let marks):
            guard canReviewPhoto, let review else { throw SaveNotice.Failure.unavailable }
            access = reviewAccess
            switch review {
            case .photo(let draft): source = .photo(draft.photo, marks)
            case .video(let video): source = .draft(video.draft, muted: video.muted, marks)
            }
        case .item(let id):
            let now = wall()
            (source, access, deadline) = try await pairing.vault.inspect { state, vault in
                guard let item = state.history[id], state.saveSupport(for: item, at: now) == .ready
                else { throw SaveNotice.Failure.unavailable }
                return (try state.saveSource(item, vault: vault, at: now), vault.viewingAccess(for: item.conversation),
                        item.deadline)
            }
            record = SaveRecord { [weak self] in try await self?.prepareNotice(for: id) }
                finish: { [weak self] in await self?.settle($0, saved: $1) }
        }

        // Only a video takes long enough to show progress and keep the screen awake. The user can record
        // while a photo is saved.
        if case .photo = source {} else {
            saves.progress = 0
            UIApplication.shared.isIdleTimerDisabled = true
        }
        saves.waiting = false
        _ = camera.calls // Starts listening.
        let calls = NotificationCenter.default.addObserver(forName: CallMonitor.began, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saves.stop(.call) }
        }
        defer {
            NotificationCenter.default.removeObserver(calls)
            if saves.progress != nil {
                saves.progress = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        let roll = CameraRoll(library: saves.library, files: try pairing.vault.videoFiles,
                              allowed: { access?.isValid != false }, record: record)
        let progress: CameraRoll.Progress = { [weak self, deadline] value in
            Task { @MainActor in
                guard let self, self.saves.progress != nil else { return }
                self.saves.advance(to: value)
                // The vault checks once more when the copy is ready.
                if value < 1, let deadline, self.wall() >= deadline { self.saves.stop(.expired) }
            }
        }
        switch source {
        case .photo(let photo, let marks):
            try await roll.save(photo: photo, marks: marks)
        case .draft(let draft, let muted, let marks):
            try await roll.save(draft: draft, muted: muted, marks: marks, progress: progress)
        case .video(let video, let metadata):
            try await roll.save(video: video, metadata: metadata, marks: metadata.marks, progress: progress)
        }
    }

    private func prepareNotice(for id: UUID) async throws -> UUID? {
        let now = friendTime
        return try await pairing.vault.transaction { try $0.prepareSaveNotice(for: id, now: now) }
    }

    private func settle(_ notice: UUID, saved: Bool) async {
        saves.unsettled.append((notice, saved))
        await settleSaves()
        sync()
    }

    /// The phone can lock before what Photos did is stored. Until then the notice waits, and after an hour
    /// it would tell the sender about a save that failed.
    func settleSaves() async {
        let outcomes = saves.unsettled, now = friendTime
        guard !outcomes.isEmpty else { return }
        saves.unsettled = []
        do {
            try await pairing.vault.transaction { state in
                for outcome in outcomes { state.finishSave(outcome.notice, succeeded: outcome.saved, now: now) }
            }
        } catch { saves.unsettled = outcomes + saves.unsettled }
    }
}

/// The save button’s picture. It turns into a checkmark that lands with a bounce.
struct SaveIcon: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let saved: Bool

    var body: some View {
        Image(systemName: saved ? "checkmark" : "square.and.arrow.down")
            .fontWeight(saved ? .bold : nil)
            .foregroundStyle(saved ? AnyShapeStyle(Color.onGlow) : AnyShapeStyle(.foreground))
            .contentTransition(.symbolEffect(.replace.downUp))
            .background {
                Circle().fill(Color.glow).frame(width: 40, height: 40)
                    .scaleEffect(saved ? 1 : 0.2).opacity(saved ? 1 : 0)
            }
            .scaleEffect(saved && !still ? 1.08 : 1)
            .animation(still ? .easeOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.5), value: saved)
            .sensoryFeedback(.success, trigger: saved) { $1 }
    }
}

/// In front of everything else. The questions aren't alerts, because what follows one can be another,
/// and iOS drops an alert that comes while the last one is still leaving.
struct SaveStatus: View {
    @Environment(Session.self) private var session

    var body: some View {
        let saves = session.saves
        ZStack {
            if saves.showsCard {
                Color.black.opacity(0.6).ignoresSafeArea().contentShape(Rectangle()).accessibilityHidden(true)
                ViewThatFits(in: .vertical) {
                    card
                    ScrollView { card }
                }
                .frame(maxWidth: 320)
                .padding(22)
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape) { saves.cancel() }
                .onAppear { AccessibilityNotification.ScreenChanged().post() }
            }
            // The button that started it shows a checkmark. A save from a message’s menu has no button left.
            if saves.saved != nil, !saves.confirms(nil), !saves.confirms(session.viewer.savedItem) {
                VStack {
                    Label("Saved to camera roll", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(Color.ink.opacity(0.94), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.glow.opacity(0.3)))
                        .padding(.top, 72)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .task(id: saves.saved) {
            guard let saved = saves.saved else { return }
            AccessibilityNotification.Announcement("Saved to camera roll").post()
            try? await Task.sleep(for: .seconds(2))
            saves.showedSaved(saved)
        }
        .animation(.easeOut(duration: 0.2), value: saves.saved)
    }

    private var card: some View {
        VStack(spacing: 16) {
            if let question = session.saves.question {
                Text(question.title).font(.headline).accessibilityAddTraits(.isHeader)
                if let message = question.message { Text(message).font(.subheadline) }
                HStack(spacing: 12) {
                    switch question {
                    case .first(let request):
                        cancel
                        choice("Save") { Task { await session.confirmFirstSave(request) } }.bold()
                    case .settings, .settingsInReview:
                        cancel
                        openSettings.bold()
                    }
                }
                .disabled(session.saves.opensSettings)
            } else if let progress = session.saves.progress {
                Text("Saving to camera roll…").font(.headline)
                ProgressView(value: progress).accessibilityLabel("Saving")
                cancel.disabled(progress >= 1)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.primary)
        .padding(22)
        .background(Color.ink, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Color.glow.opacity(0.22)))
    }

    private var cancel: some View { choice("Cancel") { session.saves.cancel() } }

    private var openSettings: some View {
        choice("Open Settings") { Task { await session.openSettings() } }
    }

    private func choice(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle()) }
    }
}
