import Observation
import UIKit

private struct Presentation: Sendable {
    let access: ViewingAccess
    let image: CGImage
    let seconds: Int?
    let seenAt: Date?
    let deadline: Date?
    let temporaryExpiry: Date?
    let replay: SealedPhoto?
}

private extension LocalState {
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

    func consume(_ id: UUID, now: Date, allowReplay: Bool, expected: ViewingAccess?) throws -> Presentation {
        try transaction { state, vault in
            try Task.checkCancellation()
            let (photo, item) = try state.readablePhoto(id, at: now)
            // Only the legacy standalone DM viewer may open without a thread.
            guard expected != nil || item.group == nil else { throw Viewer.Failure.unavailable }
            let access = vault.viewingAccess(for: item.conversation)
            let snap = photo.snap
            guard expected == nil || expected === access,
                  snap.retention != .replay || allowReplay else { throw Viewer.Failure.unavailable }
            let expiry = Date(timeIntervalSince1970: Double(snap.expiresAt) / 1000)
            guard snap.retention == .saved || now < expiry else { throw Viewer.Failure.unavailable }
            let sealed = SealedPhoto(ciphertext: try vault.read(id), digest: snap.digest, key: snap.key)
            let image = try PhotoCodec.render(sealed)
            if snap.retention == .saved { state.markSeen(id, at: now) }
            else { state.spend(photo, at: now) }
            return Presentation(access: access, image: image, seconds: snap.seconds, seenAt: state.history[id]?.seenAt,
                                deadline: snap.retention == .saved ? state.history[id]?.deadline : nil,
                                temporaryExpiry: snap.retention == .saved ? nil : expiry,
                                replay: snap.retention == .replay ? sealed : nil)
        }
    }
}

@MainActor @Observable
final class Viewer: NSObject {
    enum Failure: Error { case unavailable }

    private let vault: Vault
    private let wall: () -> Date
    private let monotonic: () -> ContinuousClock.Instant
    private var active = true
    private(set) var generation = UUID()
    private var conversation: VerifiedThread?
    private var current: (id: UUID, access: ViewingAccess, image: CGImage, deadline: Date?)?
    private var seconds: Int?
    private var endsAt: ContinuousClock.Instant?
    private var pending: (id: UUID, access: ViewingAccess, sealed: SealedPhoto, expiry: Date, seconds: Int?)?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored private var nextSweep: Date?
    @ObservationIgnored var refreshSession: (() async -> Void)?

    var image: CGImage? {
        guard let current, current.access.isValid, current.deadline.map({ wall() < $0 }) ?? true else { return nil }
        return current.image
    }
    private var opening: (id: UUID, request: UUID)?
    var isOpening: Bool { opening != nil }
    var replayID: UUID? {
        guard current == nil, !isOpening, let pending, pending.access.isValid, wall() < pending.expiry else { return nil }
        return pending.id
    }

    convenience init(vault: Vault) {
        self.init(vault: vault, wall: Date.init, monotonic: { .now })
        refresh()
    }

    init(vault: Vault, wall: @escaping () -> Date, monotonic: @escaping () -> ContinuousClock.Instant) {
        self.vault = vault
        self.wall = wall
        self.monotonic = monotonic
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(revoked), name: ViewingAccess.revoked, object: nil)
        for name in [UIApplication.willResignActiveNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
    }

    @objc private func revoked() {
        if conversation?.access.isValid == false { leaveConversation() }
        if pending?.access.isValid == false { pending = nil }
        if current?.access.isValid == false { dismiss() }
    }

    @objc private func interrupted() { setActive(false) }

    func setActive(_ active: Bool) {
        self.active = active
        if active {
            refresh()
        } else {
            cleanup?.cancel()
            leaveConversation()
        }
    }

    func update(_ thread: VerifiedThread?, deadline: Date?) {
        checkTime()
        guard active else { return }
        if conversation?.access !== thread?.access { leaveConversation() }
        conversation = thread?.access.isValid == true ? thread : nil
        schedule(deadline)
    }

    func thread(for peer: UUID) -> [ChatItem] { thread(for: .direct(peer)) }

    func thread(for thread: ConversationID) -> [ChatItem] {
        guard active, let conversation, conversation.thread == thread, conversation.access.isValid else { return [] }
        let now = wall()
        return conversation.items.filter { $0.available(at: now) }
    }

    func policy(for peer: UUID) -> ChatPolicy { policy(for: .direct(peer)) }

    func policy(for thread: ConversationID) -> ChatPolicy {
        guard active, let conversation, conversation.thread == thread, conversation.access.isValid else { return .initial }
        return conversation.policy
    }

    func canReveal(_ item: ChatItem) -> Bool {
        guard active, let conversation, conversation.access.isValid, conversation.thread == item.conversation,
              item.available(at: wall()), conversation.items.contains(item) else { return false }
        return !item.isUnread || item.content == .setting || (item.group == nil && item.policy?.duration == .never)
    }

    func markSeen(_ id: UUID, peer: UUID) async throws -> Bool {
        try await markSeen(id, in: .direct(peer))
    }

    func markSeen(_ id: UUID, in thread: ConversationID) async throws -> Bool {
        guard current == nil, !isOpening, let access = conversation?.access,
              let item = self.thread(for: thread).first(where: { $0.id == id }),
              item.isUnread, item.inline else { return false }
        let now = wall()
        return try await vault.transaction { state, vault in
            try Task.checkCancellation()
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
        let request = generation
        let (sealed, deadline) = try await vault.previewSource(id, in: thread, access: access, now: wall())
        guard request == generation, access.isValid else { throw Failure.unavailable }
        let image = try await decode(sealed)
        try Task.checkCancellation()
        guard request == generation, access.isValid, deadline.map({ wall() < $0 }) ?? true,
              self.thread(for: thread).contains(where: { $0.id == id }) else { throw Failure.unavailable }
        return image
    }

    func open(_ id: UUID, now: Date, replacing replay: UUID? = nil) async throws -> CGImage {
        guard active, !isOpening, current == nil else { throw Failure.unavailable }
        if refreshSession != nil, conversation?.access.isValid != true { throw Failure.unavailable }
        if let conversation, !thread(for: conversation.thread).contains(where: { $0.id == id }) {
            throw Failure.unavailable
        }
        let allowReplay = replayID.map { $0 == replay } ?? true
        let request = UUID()
        opening = (id, request)
        defer { if opening?.request == request { opening = nil } }
        let view = try await vault.consume(id, now: now, allowReplay: allowReplay, expected: conversation?.access)
        try Task.checkCancellation()
        guard active, opening?.request == request, view.access.isValid,
              (view.deadline ?? view.temporaryExpiry).map({ wall() < $0 }) ?? true else {
            throw Failure.unavailable
        }
        if let sealed = view.replay, let expiry = view.temporaryExpiry {
            pending = (id, view.access, sealed, expiry, view.seconds)
        }
        let deadline = view.deadline ?? temporaryDeadline(view.temporaryExpiry)
        current = (id, view.access, view.image, deadline)
        seconds = view.seconds
        if let index = conversation?.items.firstIndex(where: { $0.id == id }) {
            conversation?.items[index].seenAt = view.seenAt
        }
        if let deadline { schedule(min(nextSweep ?? deadline, deadline)) }
        return view.image
    }

    private func temporaryDeadline(_ expiry: Date?) -> Date? {
        guard case .group = conversation?.thread else { return nil }
        return expiry
    }

    func didDisplay() {
        guard image != nil, endsAt == nil, let seconds else { return }
        let deadline = monotonic() + .seconds(seconds)
        endsAt = deadline
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.checkTime()
        }
    }

    func dismiss() {
        opening = nil
        timer?.cancel()
        endsAt = nil
        current = nil
        if let pending, wall() >= pending.expiry { self.pending = nil }
    }

    func replay() throws -> CGImage {
        checkTime()
        guard active, let id = replayID, let pending else { throw Failure.unavailable }
        self.pending = nil
        let decoded = try PhotoCodec.render(pending.sealed)
        guard pending.access.isValid, wall() < pending.expiry else { throw Failure.unavailable }
        current = (id, pending.access, decoded, temporaryDeadline(pending.expiry))
        seconds = pending.seconds
        return decoded
    }

    func leaveConversation() {
        generation = UUID()
        conversation = nil
        pending = nil
        dismiss()
    }

    func deleteSaved(_ id: UUID) async throws {
        try await deleteItem(id, savedOnly: true)
    }

    func deleteItem(_ id: UUID, in thread: ConversationID? = nil, savedOnly: Bool = false) async throws {
        if let thread, let conversation, conversation.thread != thread { throw Failure.unavailable }
        let scope = thread ?? conversation?.thread
        if current?.id == id || opening?.id == id { dismiss() }
        if let index = conversation?.items.firstIndex(where: { $0.id == id }) {
            generation = UUID()
            conversation?.items.remove(at: index)
        }
        try await vault.transaction { state in
            guard let item = state.history[id],
                  scope.map({ item.conversation == $0 }) ?? (item.group == nil) else { throw Failure.unavailable }
            if let photo = state.inbox.first(where: { $0.id == id }), photo.snap.retention == .saved {
                state.spend(photo)
            } else if !savedOnly, case .text = item.content {
                state.history.removeValue(forKey: id)
            } else {
                throw Failure.unavailable
            }
        }
        if refreshSession == nil { refresh() }
    }

    private func checkTime() {
        if let endsAt, monotonic() >= endsAt { dismiss() }
        if let deadline = current?.deadline, wall() >= deadline { dismiss() }
        if let pending, wall() >= pending.expiry { self.pending = nil }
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
        nextSweep = next
        if let next { refresh(after: max(0.001, next.timeIntervalSince(wall()))) }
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
