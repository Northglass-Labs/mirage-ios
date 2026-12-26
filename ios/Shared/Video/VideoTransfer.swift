import Foundation
import SignalKit

struct VideoRetry: Codable, Equatable, Sendable {
    var after: Int64 = 0
    private var attempts = 0

    mutating func wait(now: Int64, minimum: Int64 = 2_000) {
        after = now + min(300_000, minimum << attempts)
        attempts = min(8, attempts + 1)
    }

    /// No wait is longer than five minutes. This phone's clock may have gone back since.
    func isOver(at now: Int64) -> Bool { Self.isOver(after, at: now) }
    static func isOver(_ after: Int64, at now: Int64) -> Bool { after <= now || after > now + 300_000 }

    /// Wait just this long, however often it has failed. A frozen packet ages with every reply.
    mutating func hold(now: Int64, for delay: Int64) { self = VideoRetry(after: now + delay) }
}

extension VideoRetry? {
    /// Wait, and longer each time.
    mutating func backOff(now: Int64) {
        var next = self ?? VideoRetry()
        next.wait(now: now)
        self = next
    }
}

struct VideoCancellation: Codable, Equatable, Sendable {
    let sender: Card
    let deadline: Int64
    var retry = VideoRetry()
}

struct VideoSend: Codable, Equatable, Sendable {
    struct Copy: Codable, Equatable, Sendable {
        let peer: Card
        let deliveryID: UUID
        // Missing until the parts are up, as a packet that waits through a long conversation
        // can't be opened. Build 6 sealed it at once.
        var packet: ControlPacket?
        // What to seal, with the video's key. Missing once the packet is final.
        var descriptor: VideoDescriptor?
        /// Left out of a story after the relay had heard of it.
        var dropped: Bool?

        func envelope(_ manifest: VideoManifest, expiry: Int64) -> Envelope? {
            guard var delivery = packet?.delivery(to: peer.id, id: deliveryID, expiresAt: expiry,
                                                  attachment: manifest.attachmentID) else { return nil }
            delivery.videoManifest = manifest
            return delivery
        }
    }

    let sender: Card
    let messageID: UUID
    let expiresAt: Int64
    var batch: GroupBatch?
    var copies: [Copy]
    let generations: [UUID: UUID]
    let policy: ChatPolicy?
    // Missing on sends queued by Build 6, which only made version 1 clips.
    let needs: Capability?
    var deadline: Int64
    var progress: GroupProgress
    var uploadID: UUID?
    var lastPart: Int?
    var submitted = false
    var admitted: Bool?
    /// The audience of this story is fixed, because the relay may know it. Friends can still drop out.
    var reserving: Bool?
    var retry = VideoRetry()

    var isStory: Bool { needs == .stories }
    /// Everyone who is part of the next commit. The relay has the copies of an admitted story, except those
    /// that it still had no room for. A group's commit is repeated whole.
    var active: [Copy] {
        let admitted = isStory && admitted == true
        return copies.filter { $0.dropped != true && (!admitted || progress.recipients[$0.peer.id] == .queued) }
    }

    /// Everyone still waiting for it is known to have a full inbox.
    func isRefused(by full: Set<UUID>) -> Bool {
        !full.isEmpty && progress.recipients.allSatisfy { $0.value != .queued || full.contains($0.key) }
    }

    // Only a confirmed success guarantees the relay skips this copy.
    // A lost reply or a conflicting inbox may still leave a pending grant.
    private func relaySkips(_ copy: Copy) -> Bool {
        (batch != nil || isStory) && admitted == true && progress.recipients[copy.peer.id] == .sent
    }

    var isSealed: Bool { active.allSatisfy { $0.packet != nil } }

    /// Return the sessions to save together with these packets.
    mutating func seal(_ manifest: VideoManifest, story: Story?, records: SignalRecords, now: Int64) throws -> SignalRecords {
        let pins = Dictionary(uniqueKeysWithValues: copies.map { ($0.peer.id, $0.peer.identityKey) })
        let engine = SignalEngine(id: sender.id, records: records, pins: pins)
        for index in copies.indices where copies[index].packet == nil && copies[index].dropped != true {
            if isStory {
                guard let story else { throw VideoDescriptor.Failure.invalidDescriptor }
                let packet = StoryPacket(story, to: copies[index].peer.id, delivery: copies[index].deliveryID)
                copies[index].packet = try packet.sealed(by: engine, now: now)
                continue
            }
            guard let descriptor = copies[index].descriptor else { throw VideoDescriptor.Failure.invalidDescriptor }
            copies[index].packet = try descriptor.sealed(by: engine, now: now)
            let digest = try copies[index].envelope(manifest, expiry: expiresAt)?.digest(sender: sender.id)
            batch?.entries[index].digest = digest
        }
        return try engine.records()
    }

    /// The relay admitted nothing, so the next commit can use newer packets.
    mutating func unseal() {
        submitted = false
        for index in copies.indices where isStory || copies[index].descriptor != nil {
            copies[index].packet = nil
            batch?.entries[index].digest = nil
        }
    }

    mutating func forgetKey() {
        for index in copies.indices { copies[index].descriptor = nil }
    }

    func awaitsConfirmation(in state: LocalState) -> Bool {
        !isStory && copies.contains { !relaySkips($0) && state.awaitsFriendConfirmation($0.peer.id) }
    }

    func authorized(in state: LocalState, manifest: VideoManifest, now: Int64) -> Bool {
        guard isSealed || !submitted else { return false }
        if isStory {
            guard state.stories.values.contains(where: { $0.message == messageID && $0.author == sender.id }) else { return false }
            // Its other friends were dropped by now. A commit that may have arrived is repeated as it was.
            return submitted ? uploadID != nil : !active.isEmpty
        }
        if let batch, submitted || admitted == true {
            // Retrying must send the entire original commit, including every
            // already-delivered packet. Never rebuild a batch from today's roster.
            guard submitted, uploadID != nil, batch.sender.id == sender.id,
                  batch.messageID == messageID, batch.expiresAt == expiresAt,
                  batch.expectedPolicy == policy.map(PolicyStamp.init),
                  batch.entries.count == copies.count else { return false }
            for (entry, copy) in zip(batch.entries, copies) {
                guard entry.recipient.id == copy.peer.id, entry.deliveryID == copy.deliveryID,
                      let envelope = copy.envelope(manifest, expiry: expiresAt), let digest = entry.digest,
                      (try? envelope.digest(sender: sender.id)) == digest else { return false }
            }
        }
        guard copies.allSatisfy({ copy in
            if relaySkips(copy) { return true }
            guard let contact = state.contacts[copy.peer.id] else { return false }
            return contact.card == copy.peer && !contact.changed &&
                contact.suspensionGeneration == generations[copy.peer.id]
        }) else { return false }
        if let batch {
            // A lost or partial admission may predate a later roster change.
            // Only the exact frozen commit can resolve it, never new uploads.
            if submitted { return true }
            guard let roster = try? state.audience(for: batch.groupID, now: now),
                  roster.revision == batch.revision, let me = roster.member(sender.id),
                  GroupParticipant(me) == batch.sender,
                  roster.recipients(excluding: sender.id).map(GroupParticipant.init) == batch.entries.map(\.recipient)
            else { return false }
            return policy == nil || policy == roster.policy
        }
        guard let peer = copies.first?.peer.id, state.canTransferVideo(to: peer) else { return false }
        return policy == nil || policy == state.policy(for: peer)
    }
}

extension VideoManifest {
    func fraction(of bytes: Int) -> Double {
        let total = parts.reduce(0) { $0 + $1.size }
        return total > 0 ? min(1, Double(bytes) / Double(total)) : 0
    }
}

/// What a row says about its own video on the way out.
enum UploadState: Equatable {
    case paused, finishing
    case sending(Double)

    init(_ send: VideoSend, _ manifest: VideoManifest) {
        if send.retry.after > 0 { self = .paused }
        else if send.submitted || send.lastPart == manifest.parts.indices.last { self = .finishing }
        else { self = .sending(manifest.fraction(of: manifest.parts.prefix((send.lastPart ?? -1) + 1).reduce(0) { $0 + $1.size })) }
    }

    /// `live` is newer than what the vault has. A part that starts again must not take the number back.
    func text(live: Double?) -> String {
        switch self {
        case .paused: "Upload paused. Mirage will retry automatically."
        case .finishing: "Finishing upload…"
        // The relay hasn't got all of it until the upload is finishing.
        case .sending(let stored): "Uploading · \(min(99, Int(max(stored, live ?? 0) * 100)))%"
        }
    }
}

extension VideoDescriptor {
    func sealed(by engine: SignalEngine, now: Int64) throws -> ControlPacket {
        let packet = try engine.seal(JSONEncoder().encode(self), to: recipient.id, now: now)
        guard (1...65_536).contains(packet.bytes.count) else { throw Relay.Failure.status(413) }
        return ControlPacket(packet)
    }
}

extension LocalState {
    mutating func updateVideo(_ id: UUID, send: VideoSend) {
        if history[id] != nil {
            history[id]?.status = send.progress.status
            if send.batch != nil { history[id]?.progress = send.progress }
        }
        for (peer, status) in send.progress.recipients where stories[id]?.recipients?[peer] != nil {
            stories[id]?.recipients?[peer] = status
        }
        if send.batch == nil {
            statuses[send.messageID]?.status = send.progress.status
            trimStatuses()
        }
        if send.progress.queued > 0 {
            videoOutbox[id] = send
        } else {
            videoOutbox[id] = nil
            if videos[id] == nil, stories[id] == nil { videoAssets[id] = nil }
        }
    }

    mutating func failVideo(_ id: UUID, now: Int64, review: Bool = false) {
        guard var send = videoOutbox[id] else { return }
        // A commit-level rejection can leave an unfinished reservation open.
        // Store its owner and capped deadline before dropping the local asset.
        if let upload = send.uploadID, send.admitted != true, send.deadline > now {
            videoCancellations[upload] = VideoCancellation(sender: send.sender, deadline: send.deadline)
        }
        send.progress.finish(nil, status: .failed, review: review)
        updateVideo(id, send: send)
    }

    /// Don't let a key wait with an upload that can no longer use it. A commit without an answer keeps
    /// its packets. Before a commit, losing any recipient ends the send, even while it waits to retry.
    mutating func pruneUploads(now: Int64, ready: Set<UUID>) {
        for (id, send) in videoOutbox {
            if send.submitted {
                videoOutbox[id]?.forgetKey()
                continue
            }
            if let group = send.batch?.groupID {
                // The next step decides about a group whose change or timer isn't settled.
                guard canJudge(group, ready: ready), groups[group]?.pendingPolicy == nil,
                      pendingGroupChanges?[group] == nil else { continue }
            }
            trimStory(id)
            guard let send = videoOutbox[id] else { continue }
            guard let manifest = videoAssets[id], !send.authorized(in: self, manifest: manifest, now: now) else { continue }
            failVideo(id, now: now, review: true)
        }
    }

    mutating func sweepVideoTransfers(at now: Int64) -> Date? {
        var next: Int64?
        for (id, send) in videoOutbox {
            if send.deadline <= now { failVideo(id, now: now) }
            else { next = min(next ?? send.deadline, send.deadline) }
        }
        for (id, incoming) in videoInbox {
            let end = incoming.envelope.expiresAt
            if end <= now { discardDownload(id) }
            else { next = min(next ?? end, end) }
        }
        for (key, rejection) in videoRejections {
            if rejection.deadline <= now { videoRejections[key] = nil }
            else { next = min(next ?? rejection.deadline, rejection.deadline) }
        }
        for (id, cancellation) in videoCancellations {
            if cancellation.deadline <= now { videoCancellations[id] = nil }
            else { next = min(next ?? cancellation.deadline, cancellation.deadline) }
        }
        return next.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
}

private struct VideoReservation: Encodable {
    let manifest: VideoManifest
    let batch: GroupBatch?
    let messageID: String?
    let recipient: String?
    let deliveryID: String?
    let expiresAt: Int64?
    let story: Audience?

    struct Audience: Encodable {
        struct Entry: Encodable { let recipient: String; let deliveryID: String }
        let expiresAt: Int64
        let entries: [Entry]
    }

    init(send: VideoSend, manifest: VideoManifest) {
        self.manifest = manifest
        batch = send.batch
        // The same list each time, even if someone has dropped out since.
        story = !send.isStory ? nil : Audience(expiresAt: send.expiresAt, entries: send.copies.map {
            Audience.Entry(recipient: $0.peer.id.relayID, deliveryID: $0.deliveryID.relayID)
        })
        let direct = batch == nil && story == nil ? send.copies.first : nil
        messageID = direct == nil ? nil : send.messageID.relayID
        recipient = direct?.peer.id.relayID
        deliveryID = direct?.deliveryID.relayID
        expiresAt = direct == nil ? nil : send.expiresAt
    }
}

private struct UploadStatus: Decodable, Sendable {
    @RelayID var uploadID: UUID
    let deadline: Int64
    let missing: [Int]
}

private struct VideoCommit: Encodable {
    let uploadID: String
    let batch: GroupBatch?
    let deliveries: [Envelope]
}

private struct VideoResults: Decodable, Sendable {
    struct Result: Decodable, Sendable {
        @RelayID var deliveryID: UUID
        let status: Int
    }
    let results: [Result]
}

struct VideoTransfer: Sendable {
    /// Hears which video is uploading and how much of it the relay has or is getting.
    @TaskLocal static var progress: (@Sendable (UUID, Double) -> Void)?
    enum Failure: Error { case unsupported, unadvertised, duplicate }
    let vault: Vault
    let relay: Relay
    let ready: Set<UUID>?

    init(vault: Vault, relay: Relay, ready: Set<UUID>? = nil) {
        self.vault = vault
        self.relay = relay
        self.ready = ready
    }

    private enum Job: Sendable {
        case cancel(UUID)
        case upload(UUID, VideoSend, VideoManifest)
        case download(UUID, VideoReceive)

        private static func sends(submitted: Bool, in state: LocalState, ready: Set<UUID>,
                                  now: Int64) -> [UUID: VideoSend] {
            state.videoOutbox.filter {
                $0.value.submitted == submitted && $0.value.retry.isOver(at: now)
                    && state.canJudge($0.value.batch?.groupID, ready: ready)
                    && !$0.value.awaitsConfirmation(in: state)
            }
        }

        /// Submitted sends can't be sealed again, and after a few replies their packets can't be opened.
        /// The longest waiting goes first.
        static func frozen(in state: LocalState, ready: Set<UUID>, now: Int64) -> [Job] {
            sends(submitted: true, in: state, ready: ready, now: now)
                .sorted { $0.value.retry.after < $1.value.retry.after }
                .compactMap { id, item in state.videoAssets[id].map { .upload(id, item, $0) } }
        }

        static func next(in state: LocalState, ready: Set<UUID>, now: Int64) -> Job? {
            if let cancellation = state.videoCancellations.first(where: {
                $0.value.sender == state.account?.card && $0.value.deadline > now && $0.value.retry.isOver(at: now)
            }) {
                return .cancel(cancellation.key)
            }
            let sends = sends(submitted: false, in: state, ready: ready, now: now)
            let receives = state.videoInbox.filter {
                $0.value.retry.isOver(at: now) && ($0.value.descriptor != nil || state.stories[$0.key]?.loads == true)
                    && state.canJudge($0.value.groupID, ready: ready)
            }
            // Nobody waits for a story as for a message. One that is being watched loads by itself.
            for stories in [false, true] {
                let send = sends.filter { $0.value.isStory == stories }.min { $0.value.deadline < $1.value.deadline }
                let receive = receives.filter { ($0.value.story == true) == stories }
                    .min { $0.value.envelope.expiresAt < $1.value.envelope.expiresAt }
                if let (id, item) = receive, item.envelope.expiresAt <= (send?.value.deadline ?? .max) {
                    return .download(id, item)
                }
                if let (id, item) = send, let manifest = state.videoAssets[id] {
                    return .upload(id, item, manifest)
                }
            }
            return nil
        }
    }

    // Each foreground pass handles chat, trust and timers first. It then does
    // one job, and another for as long as `goesOn` says so. Never spin
    // while every remaining job is waiting for a refresh or retry deadline.
    // True follows only a part, a commit or a job that ended, or a cancellation
    // that now waits to retry. So the caller can go again at once, even if
    // something else failed.
    func step(now: Date) async throws -> Bool {
        try await step(clock: SyncTime(now))
    }

    func step(clock: SyncTime, goesOn: @Sendable () async throws -> Bool = { false }) async throws -> Bool {
        try Task.checkCancellation()
        let groups: Set<UUID>
        if let ready { groups = ready }
        else if try await vault.inspect({ state, _ in
            state.videoOutbox.values.contains { $0.batch != nil } ||
                state.videoInbox.values.contains { $0.envelope.group != nil }
        }) {
            groups = try await GroupService(vault: vault, relay: relay).refreshGroups().ready
        } else { groups = [] }
        let (account, frozen) = try await vault.inspect { state, _ in
            (try state.enrolled(), Job.frozen(in: state, ready: groups, now: clock.milliseconds))
        }
        // Every sync tries these before anything else. After an error the rest go first next time.
        // One that would only meet a full inbox again is skipped, and so goes before the others then.
        var failure: Error?, full = Set<UUID>()
        for job in frozen where failure == nil {
            if case .upload(_, let send, _) = job, send.isRefused(by: full) { continue }
            failure = try await run(job, account: account, clock: clock, ready: groups, full: &full)
            try Task.checkCancellation()
        }
        // The relay may refuse them for hours, so other jobs run either way.
        while true {
            if let job = try await next(account, ready: groups, clock: clock),
               let error = try await run(job, account: account, clock: clock, ready: groups, full: &full) { throw error }
            let more = try await next(account, ready: groups, clock: clock) != nil
            if more, try await goesOn() { continue }
            // Throwing would also pause the other jobs until the next refresh.
            if let failure, !more { throw failure }
            return more
        }
    }

    private func next(_ account: Account, ready: Set<UUID>, clock: SyncTime) async throws -> Job? {
        try await vault.inspect { state, _ in
            try state.requireCurrentAccount(account)
            return Job.next(in: state, ready: ready, now: clock.milliseconds)
        }
    }

    /// Returns the error if the job stays queued to try again. Adds everyone whose inbox is full.
    private func run(_ job: Job, account: Account, clock: SyncTime, ready groups: Set<UUID>,
                     full: inout Set<UUID>) async throws -> Error? {
        let client = relay.authenticated(account)
        do {
            switch job {
            case .cancel(let upload):
                _ = try await client.post(.videoCancel, ["uploadID": upload.relayID], as: Empty.self)
                try await vault.transaction { state in
                    try state.requireCurrentAccount(account)
                    state.videoCancellations[upload] = nil
                }
            case let .upload(id, send, manifest):
                guard account.card == send.sender else { throw Pairing.Failure.identityChanged }
                full.formUnion(try await upload(id, send: send, manifest: manifest, account: account, client: client,
                                                clock: clock))
            case let .download(id, item):
                guard account.card == item.owner else { throw Pairing.Failure.identityChanged }
                try await download(id, item: item, account: account, client: client, clock: clock, ready: groups)
            }
        } catch {
            let code: Int?
            if case Relay.Failure.status(let status) = error { code = status } else { code = nil }
            let permanent = [400, 401, 403, 404, 405, 409, 411, 413].contains(code ?? 0)
            let delay: Int64 = code == 429 ? 60_000 : 2_000
            let terminal = try await vault.transaction { state -> Bool in
                try state.requireCurrentAccount(account)
                switch job {
                case .cancel(let upload):
                    // The relay refuses cancellation for admitted or spent
                    // grants. Retry only uncertain cleanup, never the send.
                    if permanent { state.videoCancellations[upload] = nil }
                    else { state.videoCancellations[upload]?.retry.wait(now: clock.milliseconds, minimum: delay) }
                    return true
                case .upload(let id, let send, _):
                    let unsupported = error as? Failure == .unsupported
                    if permanent || unsupported || error is VideoParts.Failure {
                        state.failVideo(id, now: clock.milliseconds, review: code == 409 || unsupported)
                        return true
                    }
                    // A sender quota rejection on initial commit rules out
                    // admission. Unlike a lost reply, the next try needs review.
                    if code == 429, !send.submitted { state.videoOutbox[id]?.unseal() }
                    if state.videoOutbox[id]?.submitted == true {
                        // The relay may have admitted these packets, so they can't change.
                        state.videoOutbox[id]?.forgetKey()
                        state.videoOutbox[id]?.retry.hold(now: clock.milliseconds, for: delay)
                    } else {
                        // The app went away. Nothing failed, and the next sync sends the same part.
                        guard !Task.isCancelled else { return false }
                        state.videoOutbox[id]?.retry.wait(now: clock.milliseconds, minimum: delay)
                    }
                case .download(let id, _):
                    if permanent {
                        try state.rejectDownload(id, now: clock.milliseconds, permanent: true)
                        return true
                    }
                    if error is Pairing.Failure {
                        // A group rejoined during this step waits for its own refresh.
                        if state.canJudge(state.videoInbox[id]?.groupID, ready: groups) { state.revokeDownload(id) }
                        return true
                    }
                    // Someone stopped watching a story, or the app went away. Nothing failed.
                    guard !Task.isCancelled else { return false }
                    state.videoInbox[id]?.retry.wait(now: clock.milliseconds, minimum: delay)
                }
                return false
            }
            return terminal ? nil : error
        }
        return nil
    }

    /// Loads the next part of a story now. Returns how much of it is here.
    func load(_ id: UUID, account: Account, clock: SyncTime) async throws -> Double {
        guard let item = try await vault.inspect({ state, _ in state.videoInbox[id] }),
              let manifest = item.envelope.videoManifest else { throw ViewingFailure.unavailable }
        var full = Set<UUID>()
        if let error = try await run(.download(id, item), account: account, clock: clock, ready: [], full: &full) {
            // Only the relay's answer to the acknowledgement can be missing then. The next sync repeats it.
            guard try await vault.inspect({ state, _ in state.videoAssets[id] != nil }) else { throw error }
            return 1
        }
        let directory = try vault.videoFiles.staging.appending(path: id.uuidString)
        let missing = manifest.parts.filter {
            !FileManager.default.fileExists(atPath: directory.appending(path: "\($0.index).part").path)
        }
        return missing.count == manifest.parts.count ? 1 : 1 - Double(missing.count) / Double(manifest.parts.count)
    }

    /// Returns everyone whose inbox had no room.
    private func upload(_ id: UUID, send queued: VideoSend, manifest: VideoManifest, account: Account,
                        client: Relay, clock: SyncTime) async throws -> Set<UUID> {
        var send = queued
        if send.isStory, send.uploadID == nil {
            let supported = send.reserving == true ? [] : try await client.supporting(send.copies.map(\.peer.id), .stories)
            guard let settled = try await vault.transaction({ state -> VideoSend? in
                try state.requireCurrentAccount(account)
                return state.settleStoryAudience(id, supported: supported, now: clock.milliseconds)
            }) else { return [] }
            send = settled
        }
        guard try await vault.transaction({ [send] state -> Bool in
            try state.requireCurrentAccount(account)
            guard state.videoOutbox[id]?.messageID == send.messageID else { return false }
            state.trimStory(id)
            guard let send = state.videoOutbox[id] else { return false }
            let now = clock.milliseconds
            guard send.deadline > now, send.authorized(in: state, manifest: manifest, now: now) else {
                state.failVideo(id, now: now, review: send.deadline > now)
                return false
            }
            return !send.awaitsConfirmation(in: state)
        }) else { return [] }
        let status: UploadStatus
        if let upload = send.uploadID {
            status = try await client.post(.videoStatus, ["uploadID": upload.relayID], as: UploadStatus.self)
        } else {
            // The relay never learns the format. It can enforce version 2 only past 64 parts.
            if send.isStory {
                // Asked above.
            } else if send.needs == .build7 {
                guard try await client.videoSupport(send.copies.map(\.peer.id), needs: .build7)
                else { throw Failure.unsupported }
            } else if send.batch != nil, !send.isSealed {
                // It takes a group reservation without digests only from an account with version 2.
                do { try await client.advertise(.build7) }
                catch Relay.Failure.status(let code) where [400, 404].contains(code) { throw Failure.unadvertised }
            }
            status = try await client.post(.videoReserve, VideoReservation(send: send, manifest: manifest),
                                           as: UploadStatus.self)
        }
        try Task.checkCancellation()
        guard send.uploadID == nil || status.uploadID == send.uploadID, status.deadline <= send.expiresAt,
              status.deadline >= send.expiresAt - 300_000, status.missing.count <= manifest.parts.count,
              status.missing == Array(Set(status.missing)).sorted(),
              status.missing.allSatisfy(manifest.parts.indices.contains),
              !send.submitted || status.missing.isEmpty,
              send.lastPart == nil || send.lastPart != status.missing.first else { throw Relay.Failure.invalidResponse }
        let current = try await vault.transaction { [send] state -> VideoSend? in
            try state.requireCurrentAccount(account)
            state.trimStory(id)
            guard var current = state.videoOutbox[id], current.messageID == send.messageID else { return nil }
            current.uploadID = status.uploadID
            current.deadline = min(current.deadline, status.deadline)
            let now = clock.milliseconds
            guard current.deadline > now, current.authorized(in: state, manifest: manifest, now: now) else {
                state.videoOutbox[id] = current
                state.failVideo(id, now: now, review: current.deadline > now)
                return nil
            }
            // A receipt may have been queued during reserve/status. Keep
            // the reservation and its capped expiry without marking a commit.
            guard !current.awaitsConfirmation(in: state) else {
                state.videoOutbox[id] = current
                return nil
            }
            if status.missing.isEmpty {
                // Save the packets with this mark and their sessions. A relaunch then sends the same ones.
                guard let records = try? current.seal(manifest, story: state.stories[id], records: state.records,
                                                      now: now) else {
                    state.videoOutbox[id] = current
                    state.failVideo(id, now: now, review: true)
                    return nil
                }
                state.records = records
            }
            current.submitted = status.missing.isEmpty
            state.videoOutbox[id] = current
            return current
        }
        guard let current else { return [] }
        if let index = status.missing.first {
            let bytes = try VideoParts.ciphertext(manifest.parts[index], assetID: id, in: vault.videoFiles.committed)
            let missing = Set(status.missing), report = Self.progress
            let done = manifest.parts.indices.reduce(0) { $0 + (missing.contains($1) ? 0 : manifest.parts[$1].size) }
            try await client.uploadPart(bytes, uploadID: status.uploadID, index: index) { sent in
                report?(id, manifest.fraction(of: done + min(Int(sent), bytes.count)))
            }
            try await vault.transaction { [send] state in
                try state.requireCurrentAccount(account)
                guard state.videoOutbox[id]?.messageID == send.messageID else { return }
                state.videoOutbox[id]?.lastPart = index
                state.videoOutbox[id]?.retry = VideoRetry()
            }
            return []
        } else {
            let active = current.active
            let copies = active.compactMap { $0.envelope(manifest, expiry: send.expiresAt) }
            let request = VideoCommit(uploadID: status.uploadID.relayID, batch: current.batch, deliveries: copies)
            let reply = try await client.post(.videoCommit, request, as: VideoResults.self)
            guard reply.results.map(\.deliveryID) == active.map(\.deliveryID),
                  reply.results.allSatisfy({ [204, 409, 429, 500, 503].contains($0.status) })
            else { throw Relay.Failure.invalidResponse }
            let full = Set(zip(active, reply.results).filter { $1.status == 429 }.map(\.0.peer.id))
            try await vault.transaction { [send] state in
                try state.requireCurrentAccount(account)
                guard var current = state.videoOutbox[id], current.messageID == send.messageID else { return }
                current.admitted = true
                current.forgetKey()
                for (copy, result) in zip(active, reply.results) {
                    switch result.status {
                    case 204: current.progress.finish(copy.peer.id, status: .sent)
                    case 409: current.progress.finish(copy.peer.id, status: .failed)
                    default: break
                    }
                }
                if current.progress.queued > 0 {
                    // Asking again costs no quota. A full inbox may take a while to drain.
                    // Nobody waits for a story as for a message.
                    current.retry.hold(now: clock.milliseconds, for: full.isEmpty ? 2_000 : send.isStory ? 300_000 : 10_000)
                }
                state.updateVideo(id, send: current)
            }
            return full
        }
    }

    private func download(_ id: UUID, item: VideoReceive, account: Account, client: Relay, clock: SyncTime,
                          ready: Set<UUID>) async throws {
        guard let manifest = item.envelope.videoManifest else { throw Relay.Failure.invalidResponse }
        let files = try vault.videoFiles
        guard try await vault.transaction({ state -> Bool in
            guard state.videoInbox[id]?.receipt == item.receipt else { return false }
            guard try item.authorized(in: state, account: account, now: clock.milliseconds, ready: ready)
            else { throw Pairing.Failure.notReady }
            return true
        }) else { return }
        let directory = files.staging.appending(path: id.uuidString)
        let missing = manifest.parts.filter {
            !FileManager.default.fileExists(atPath: directory.appending(path: "\($0.index).part").path)
        }
        if let part = missing.first {
            try files.requireSpace(missing.reduce(0) { $0 + $1.size })
            let bytes = try await client.readPart(deliveryID: item.deliveryID, index: part.index)
            try Task.checkCancellation()
            let staged = try await vault.transaction { state -> Bool in
                guard state.videoInbox[id]?.receipt == item.receipt else { return false }
                guard try item.authorized(in: state, account: account, now: clock.milliseconds, ready: ready)
                else { throw Pairing.Failure.notReady }
                try files.stage(bytes, index: part.index, for: manifest, assetID: id)
                state.videoInbox[id]?.retry = VideoRetry()
                return true
            }
            guard staged, missing.count == 1 else { return }
        }
        do {
            try await vault.acceptDownload(id, account: account, clock: clock, ready: ready)
        } catch {
            // Nothing is wrong with it. It waits as it is until this phone's clock is right.
            if case ChatPacket.Failure.wrongClock = error { throw error }
            // Existing staging files are immutable. Discard a bad set and
            // download it again. Keep verified parts after cancellation, low
            // space or a write failure.
            if error is VideoParts.Failure || error is VideoDescriptor.Failure ||
                error is DecodingError || error is Relay.Failure || error is ChatPacket.Failure || error is MismatchedPacket {
                let settled = try await vault.transaction { state -> Bool in
                    try state.requireCurrentAccount(account)
                    let badParts = error is VideoParts.Failure
                    let key = state.videoInbox[id]?.descriptor?.key ?? state.stories[id]?.key
                    let hopeless = badParts && key.map {
                        VideoParts.canNeverOpen(SealedVideo(manifest: manifest, key: $0, assetID: id), in: files.staging)
                    } == true
                    try state.rejectDownload(id, now: clock.milliseconds, permanent: hopeless, invalidEnvelope: !badParts)
                    return state.videoRejections[item.receipt]?.isSettled == true
                }
                // No other try follows, so there is nothing to report.
                if settled { return }
            }
            throw error
        }
        try await vault.inspect { state, _ in try state.requireCurrentAccount(account) }
        _ = try await client.post(.ack, ["deliveryID": item.deliveryID.relayID], as: Empty.self)
    }
}
