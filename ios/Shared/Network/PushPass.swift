import Foundation
import Synchronization

/// When a pass has to be over.
private final class PassEnd: Sendable {
    private let deadline: ContinuousClock.Instant
    private let stop: @Sendable () -> Bool
    private let stopped = Mutex(false)

    init(deadline: ContinuousClock.Instant, stop: @escaping @Sendable () -> Bool) {
        self.deadline = deadline
        self.stop = stop
    }

    var isReached: Bool {
        if .now >= deadline || Task.isCancelled || stopped.withLock({ $0 }) { return true }
        guard stop() else { return false }
        // Or what was in hand is cut, and the next delivery begins.
        stopped.withLock { $0 = true }
        return true
    }

    /// Cancels `work` at the end, or `grace` later. Returns once nothing of it is left: a write that has begun is
    /// finished first, as the vault doesn't stop midway.
    func cut<Value: Sendable>(after grace: Duration = .zero,
                              _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await work() }
            group.addTask {
                // Nobody says when `stop` turns true. This is cancelled too, once the work is done.
                while !self.isReached {
                    try? await Task.sleep(until: min(self.deadline, .now + .milliseconds(100)), clock: .continuous)
                }
                try? await Task.sleep(for: grace)
                return nil
            }
            while let finished = try await group.next() {
                group.cancelAll()
                if let finished { return finished }
            }
            throw CancellationError()
        }
    }
}

/// What a pass knows so far.
private struct PushPass {
    let account: Account
    let client: Relay
    let clock: SyncTime
    let end: PassEnd
    /// The groups that the relay has confirmed. Nil until it was asked, and still if it didn't answer.
    var groups: Set<UUID>?
    /// Once in a pass, whatever comes of it.
    var askedForGroups = false
    /// The relay answered, and nothing went wrong with any group.
    var hasReadGroups = false
    /// What was held for a group when the pass began.
    let held: HeldForGroups
    var listed: Set<Receipt> = []
    /// Up to its last page.
    var hasListedAll = false
    /// On this phone before the pass.
    var earlier: Set<Receipt> = []
    var acknowledged: Set<Receipt> = []
    /// Listed in a way that can't be read.
    var unreadable = 0
    /// For another look at the end. `byGroups` if only the groups can make a difference.
    var skipped: [(entry: Exchange.Entry, byGroups: Bool)] = []
}

/// Reactions, receipts and the like go from one person to another, also in a group. Nothing around the packet says
/// that it is for one, and what is in it is held until the group is known.
private struct HeldForGroups: Equatable {
    private let events: Set<UUID>
    private let marks: [HeldMark]
    private let opens: Set<UUID>

    init(_ state: LocalState) {
        events = Set((state.heldEvents ?? [:]).values.filter { $0.event.groupID != nil }.map(\.event.deliveryID))
        marks = (state.heldMarks ?? []).filter { if case .group = $0.thread { true } else { false } }
        let targets = state.history.values.filter { $0.group != nil }.flatMap { ($0.openTargets ?? [:]).values }
        opens = Set(targets.filter { $0.opened == true }.map(\.token))
    }
}

private extension Exchange.Entry {
    var receipt: Receipt { .delivery(sender: sender, id: deliveryID) }
}

extension Exchange {
    /// What became of the deliveries that a pass found in the inbox.
    struct Taken: Sendable, Equatable {
        /// New on this phone. A video or a story counts with its envelope, as the app loads the rest.
        var stored = 0
        /// Neither on this phone nor finished with. The app's next sync looks at them. Until then, whoever sent them
        /// doesn't hear that the rest arrived either.
        var left = 0
    }

    /// What the extension does for a push: takes the inbox and tells the senders. It sends nothing else of this phone's.
    /// Starts no new delivery after `deadline` or once `stop()` was true, even if it isn't any more. What it asks the relay
    /// for ends then too, except for a delivery without a picture that is in hand. That one has five seconds more, so the
    /// pass returns at most about five seconds after its end, plus up to two writes. Each can wait five seconds for the
    /// app. By then nothing of it writes any more. The deadline has to leave that much before iOS's own, which ends a
    /// process that it suspends while that holds the store's lock.
    /// Throws only if it couldn't find out what is in the inbox.
    func receiveOnPush(now: Date, deadline: ContinuousClock.Instant,
                       stop: @escaping @Sendable () -> Bool) async throws -> Taken {
        let clock = SyncTime(now), end = PassEnd(deadline: deadline, stop: stop)
        await enter()
        defer { leave() }
        guard !end.isReached else { return Taken() }
        do {
            let taken = try await pass(clock: clock, end: end)
            await vault.cutLogNow()
            return taken
        } catch {
            await vault.cutLogNow()
            throw error
        }
    }

    private func pass(clock: SyncTime, end: PassEnd) async throws -> Taken {
        let (account, held) = try await vault.inspect { state, _ in (try state.enrolled(), HeldForGroups(state)) }
        var pass = PushPass(account: account, client: relay.authenticated(account), clock: clock, end: end, held: held)
        try await takeInbox(in: &pass)
        // The groups, or a confirmation further down the list, can have changed what is allowed.
        for (entry, byGroups) in pass.skipped where !end.isReached && (!byGroups || pass.groups != nil) {
            await take(entry, in: &pass)
        }
        await settle(in: pass)
        let here = try await stored(pass.listed, clock: clock)
        let left = pass.listed.subtracting(here).subtracting(pass.acknowledged)
        await tellSenders(in: &pass, leaving: left)
        return Taken(stored: here.subtracting(pass.earlier).count, left: left.count + pass.unreadable)
    }

    private func takeInbox(in pass: inout PushPass) async throws {
        var cursor: Int?
        // As many pages as a sync reads.
        for _ in 0..<10 where !pass.end.isReached {
            let page: Page
            do {
                page = try await pass.end.cut { [client = pass.client, cursor] in
                    try await client.post(.list, cursor.map { ["cursor": $0] } ?? [:], as: Page.self)
                }
            } catch {
                guard cursor == nil, !pass.end.isReached else { return }
                throw error
            }
            let entries = page.entries.compactMap(\.entry), new = Set(entries.map(\.receipt)).subtracting(pass.listed)
            pass.unreadable += page.entries.count - entries.count
            pass.listed.formUnion(new)
            pass.earlier.formUnion(try await stored(new, clock: pass.clock))
            for entry in entries where !pass.end.isReached { await take(entry, in: &pass) }
            guard let next = page.cursor, next > (cursor ?? 0) else {
                pass.hasListedAll = true
                return
            }
            cursor = next
        }
    }

    /// Those of them that are on this phone.
    private func stored(_ receipts: Set<Receipt>, clock: SyncTime) async throws -> Set<Receipt> {
        try await vault.inspect { state, _ in
            let videos = Set(state.videoInbox.values.map(\.receipt)), now = clock.milliseconds
            return receipts.filter { videos.contains($0) || (state.receipts[$0] ?? 0) > now }
        }
    }

    /// Whatever is wrong with one delivery, or with the connection, leaves only that one.
    private func take(_ entry: Entry, in pass: inout PushPass) async {
        guard var action = try? await look(at: entry, in: pass) else { return }
        if !pass.askedForGroups, !pass.end.isReached, await concernsGroup(action, in: pass) {
            await askForGroups(in: &pass)
            if action == .forGroup, pass.groups != nil, !pass.end.isReached {
                guard let next = try? await look(at: entry, in: pass) else { return }
                action = next
            }
        }
        switch action {
        case .acknowledge: pass.acknowledged.insert(entry.receipt)
        case .deferContent: pass.skipped.append((entry, byGroups: false))
        case .skip, .candidate, .forGroup: if pass.groups == nil { pass.skipped.append((entry, byGroups: true)) }
        case .waiting, .fetch, .unwanted: break
        }
    }

    private func look(at entry: Entry, in pass: PushPass) async throws -> Action {
        // A picture can take minutes, and until it is here nothing has happened to its delivery.
        try await pass.end.cut(after: entry.hasAttachment == false ? .seconds(5) : .zero) {
            [self, account = pass.account, client = pass.client, clock = pass.clock, groups = pass.groups] in
            try await receive(entry, account: account, client: client, clock: clock, groupsReady: groups, onPush: true)
        }
    }

    private func concernsGroup(_ action: Action, in pass: PushPass) async -> Bool {
        guard action == .acknowledge else { return action == .forGroup }
        return (try? await vault.inspect { state, _ in HeldForGroups(state) }).map { $0 != pass.held } == true
    }

    private func askForGroups(in pass: inout PushPass) async {
        pass.askedForGroups = true
        let groups = GroupService(vault: vault, relay: relay)
        let found = try? await pass.end.cut {
            let found = try await groups.refreshGroups(submitting: false)
            return (ready: found.ready, isWhole: found.failure == nil)
        }
        pass.groups = found?.ready
        pass.hasReadGroups = found?.isWhole == true
        // Before anything else is taken: a tap on the notification opens the chat of the last reaction.
        if pass.groups != nil { await settle(in: pass) }
    }

    /// As a sync does. But that gives up on what no delivery can still explain, and here the app gets the rest of them.
    private func settle(in pass: PushPass) async {
        guard !pass.end.isReached else { return }
        try? await vault.transaction { [account = pass.account, clock = pass.clock, ready = pass.groups ?? []] state in
            try state.requireCurrentAccount(account)
            state.settleEvents(now: clock.milliseconds, ready: ready)
            state.settleOpens(now: clock.milliseconds, ready: ready)
            state.settleMarks(now: clock.milliseconds, ready: ready)
        }
    }

    /// Every "Delivered" that waits, also from an earlier pass or from the app, and nothing else. Each begins another turn
    /// of the conversation, and a few turns later the app couldn't open what is still sealed. So nobody hears anything
    /// until the pass knows all of that: the whole inbox, and the groups, as the relay keeps the packet about a new group
    /// or its new timer with the group. Then only those don't who sent something that is `left`. `prepareMarks` sees to it
    /// that none overtakes what this phone has sealed.
    private func tellSenders(in pass: inout PushPass, leaving left: Set<Receipt>) async {
        guard pass.hasListedAll, !pass.end.isReached else { return }
        guard let (waited, isWorthIt) = try? await vault.inspect({ [clock = pass.clock] state, _ in
            // One that is settled is never opened.
            let waited = Set(left.filter { state.videoRejections[$0]?.isSettled != true }.compactMap {
                if case .delivery(let sender, _) = $0 { sender } else { nil }
            })
            return (waited, state.hasDeliveredToSend(except: waited, now: clock.milliseconds))
        }), isWorthIt else { return }
        if !pass.askedForGroups { await askForGroups(in: &pass) }
        guard pass.hasReadGroups, !pass.end.isReached else { return }
        _ = try? await pass.end.cut { [self, account = pass.account, clock = pass.clock, ready = pass.groups ?? []] in
            try await syncMarks(account: account, clock: clock, ready: ready, except: waited, onlyDelivered: true)
        }
    }

    /// The picture goes straight into its file and is never in memory as a whole. Until all of it is here, the packet
    /// stays unopened, as Signal opens it once.
    func takePicture(_ envelope: Envelope, _ entry: Entry, account: Account, client: Relay, clock: SyncTime,
                     pin: Contact?) async throws -> Action {
        // One that this phone can't take now isn't worth the download.
        if let obstacle = try await vault.transaction({ state in
            try state.photoObstacle(envelope, entry, account: account, pin: pin, now: clock.milliseconds)
        }) { return obstacle }
        let file = try vault.arrivingFile()
        // Whatever happens from here on. A photo that was stored has its picture under another name by then.
        defer { try? FileManager.default.removeItem(at: file) }
        let picture: PictureDigest
        do {
            picture = try await client.download(.fetchContent, ["deliveryID": envelope.deliveryID], to: file,
                                                limit: PhotoCodec.maximumCiphertextBytes)
        } catch Relay.Failure.status(404) { return .skip }
        let asset = UUID()
        return try await vault.transaction(adopting: file, id: asset) { state in
            guard (29...PhotoCodec.maximumCiphertextBytes).contains(picture.count) else { throw PhotoCodec.Failure.invalidSize }
            return try state.takePhoto(envelope, picture: picture, entry, account: account, pin: pin, assetID: asset,
                                       now: clock.milliseconds)
        }
    }
}
