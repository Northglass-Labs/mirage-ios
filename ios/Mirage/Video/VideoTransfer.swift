import Foundation

struct VideoRetry: Codable, Sendable {
    var after: Int64 = 0
    private var attempts = 0

    mutating func wait(now: Int64, minimum: Int64 = 2_000) {
        after = now + min(300_000, minimum << attempts)
        attempts = min(8, attempts + 1)
    }
}

struct VideoCancellation: Codable, Sendable {
    let sender: Card
    let deadline: Int64
    var retry = VideoRetry()
}

struct VideoSend: Codable, Sendable {
    struct Copy: Codable, Sendable {
        let peer: Card
        let deliveryID: UUID
        let packet: ControlPacket

        func envelope(_ manifest: VideoManifest, expiry: Int64) -> Envelope {
            var delivery = packet.delivery(to: peer.id, id: deliveryID, expiresAt: expiry,
                                           attachment: manifest.attachmentID)
            delivery.videoManifest = manifest
            return delivery
        }
    }

    let sender: Card
    let messageID: UUID
    let expiresAt: Int64
    let batch: GroupBatch?
    let copies: [Copy]
    let generations: [UUID: UUID]
    let policy: ChatPolicy?
    var deadline: Int64
    var progress: GroupProgress
    var uploadID: UUID?
    var lastPart: Int?
    var submitted = false
    var admitted: Bool?
    var retry = VideoRetry()

    // Only a confirmed success guarantees the relay skips this copy.
    // A lost reply or a conflicting inbox may still leave a pending grant.
    private func relaySkips(_ copy: Copy) -> Bool {
        batch != nil && admitted == true && progress.recipients[copy.peer.id] == .sent
    }

    func awaitsConfirmation(in state: LocalState) -> Bool {
        copies.contains { !relaySkips($0) && state.awaitsFriendConfirmation($0.peer.id) }
    }

    func authorized(in state: LocalState, manifest: VideoManifest) -> Bool {
        if let batch, submitted || admitted == true {
            // Retrying must send the entire original commit, including every
            // already-delivered packet. Never rebuild a batch from today's roster.
            guard submitted, uploadID != nil, batch.sender.id == sender.id,
                  batch.messageID == messageID, batch.expiresAt == expiresAt,
                  batch.expectedPolicy == policy.map(PolicyStamp.init),
                  batch.entries.count == copies.count else { return false }
            for (entry, copy) in zip(batch.entries, copies) {
                let envelope = copy.envelope(manifest, expiry: expiresAt)
                guard entry.recipient.id == copy.peer.id, entry.deliveryID == copy.deliveryID,
                      (try? envelope.digest(sender: sender.id)) == entry.digest else { return false }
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
            guard let roster = try? state.audience(for: batch.groupID),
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

extension LocalState {
    mutating func updateVideo(_ id: UUID, send: VideoSend) {
        if history[id] != nil {
            history[id]?.status = send.progress.status
            if send.batch != nil { history[id]?.progress = send.progress }
        }
        if send.batch == nil {
            statuses[send.messageID]?.status = send.progress.status
            trimStatuses()
        }
        if send.progress.queued > 0 {
            videoOutbox[id] = send
        } else {
            videoOutbox[id] = nil
            if videos[id] == nil { videoAssets[id] = nil }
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

    init(send: VideoSend, manifest: VideoManifest) {
        self.manifest = manifest
        batch = send.batch
        let direct = batch == nil ? send.copies.first : nil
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
    enum Failure: Error { case unsupported, duplicate }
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

        static func next(in state: LocalState, ready: Set<UUID>, now: Int64) -> Job? {
            if let cancellation = state.videoCancellations.first(where: {
                $0.value.sender == state.account?.card && $0.value.deadline > now && $0.value.retry.after <= now
            }) {
                return .cancel(cancellation.key)
            }
            func available(_ group: UUID?) -> Bool {
                guard let group else { return true }
                return ready.contains(group) || state.groups[group]?.active != true
            }
            let send = state.videoOutbox.filter {
                $0.value.retry.after <= now && available($0.value.batch?.groupID)
                    && !$0.value.awaitsConfirmation(in: state)
            }.min { $0.value.deadline < $1.value.deadline }
            let receive = state.videoInbox.filter {
                $0.value.retry.after <= now && available($0.value.envelope.group?.groupID)
            }.min { $0.value.envelope.expiresAt < $1.value.envelope.expiresAt }
            if let (id, item) = receive, item.envelope.expiresAt <= (send?.value.deadline ?? .max) {
                return .download(id, item)
            }
            if let (id, item) = send, let manifest = state.videoAssets[id] {
                return .upload(id, item, manifest)
            }
            return nil
        }
    }

    // Each foreground pass handles chat, trust and timers first. Never spin
    // while every remaining job is waiting for a refresh or retry deadline.
    func step(now: Date) async throws -> Bool {
        try await step(clock: SyncTime(now))
    }

    func step(clock: SyncTime) async throws -> Bool {
        try Task.checkCancellation()
        let groups: Set<UUID>
        if let ready { groups = ready }
        else if try await vault.inspect({ state, _ in
            state.videoOutbox.values.contains { $0.batch != nil } ||
                state.videoInbox.values.contains { $0.envelope.group != nil }
        }) {
            groups = try await GroupService(vault: vault, relay: relay).refreshGroups().ready
        } else { groups = [] }
        let (account, job) = try await vault.inspect { state, _ in
            (try state.enrolled(), Job.next(in: state, ready: groups, now: clock.milliseconds))
        }
        guard let job else { return false }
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
                try await upload(id, send: send, manifest: manifest, account: account, client: client, clock: clock)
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
                    if permanent || error is VideoParts.Failure {
                        state.failVideo(id, now: clock.milliseconds, review: code == 409)
                        return true
                    }
                    // A sender quota rejection on initial commit rules out
                    // admission. Unlike a lost reply, the next try needs review.
                    if code == 429, !send.submitted { state.videoOutbox[id]?.submitted = false }
                    state.videoOutbox[id]?.retry.wait(now: clock.milliseconds, minimum: delay)
                case .download(let id, _):
                    if permanent {
                        try state.rejectDownload(id, now: clock.milliseconds, permanent: true)
                        return true
                    }
                    if error is Pairing.Failure {
                        state.discardDownload(id)
                        return true
                    }
                    state.videoInbox[id]?.retry.wait(now: clock.milliseconds, minimum: delay)
                }
                return false
            }
            if !terminal { throw error }
        }
        return try await vault.inspect { state, _ in
            try state.requireCurrentAccount(account)
            return Job.next(in: state, ready: groups, now: clock.milliseconds) != nil
        }
    }

    private func upload(_ id: UUID, send: VideoSend, manifest: VideoManifest, account: Account,
                        client: Relay, clock: SyncTime) async throws {
        guard try await vault.transaction({ state -> Bool in
            try state.requireCurrentAccount(account)
            guard state.videoOutbox[id]?.messageID == send.messageID else { return false }
            guard send.deadline > clock.milliseconds, send.authorized(in: state, manifest: manifest) else {
                state.failVideo(id, now: clock.milliseconds, review: send.deadline > clock.milliseconds)
                return false
            }
            return !send.awaitsConfirmation(in: state)
        }) else { return }
        let status: UploadStatus
        if let upload = send.uploadID {
            status = try await client.post(.videoStatus, ["uploadID": upload.relayID], as: UploadStatus.self)
        } else {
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
        let allowed = try await vault.transaction { state -> Bool in
            try state.requireCurrentAccount(account)
            guard var current = state.videoOutbox[id], current.messageID == send.messageID else { return false }
            current.uploadID = status.uploadID
            current.deadline = min(current.deadline, status.deadline)
            guard current.deadline > clock.milliseconds, current.authorized(in: state, manifest: manifest) else {
                state.videoOutbox[id] = current
                state.failVideo(id, now: clock.milliseconds, review: current.deadline > clock.milliseconds)
                return false
            }
            // A receipt may have been queued during reserve/status. Keep
            // the reservation and its capped expiry without marking a commit.
            guard !current.awaitsConfirmation(in: state) else {
                state.videoOutbox[id] = current
                return false
            }
            current.submitted = status.missing.isEmpty
            state.videoOutbox[id] = current
            return true
        }
        guard allowed else { return }
        if let index = status.missing.first {
            let bytes = try VideoParts.ciphertext(manifest.parts[index], assetID: id, in: vault.videoFiles.committed)
            try await client.uploadPart(bytes, uploadID: status.uploadID, index: index)
            try await vault.transaction { state in
                try state.requireCurrentAccount(account)
                guard state.videoOutbox[id]?.messageID == send.messageID else { return }
                state.videoOutbox[id]?.lastPart = index
                state.videoOutbox[id]?.retry = VideoRetry()
            }
        } else {
            let copies = send.copies.map { $0.envelope(manifest, expiry: send.expiresAt) }
            let request = VideoCommit(uploadID: status.uploadID.relayID, batch: send.batch, deliveries: copies)
            let reply = try await client.post(.videoCommit, request, as: VideoResults.self)
            guard reply.results.map(\.deliveryID) == send.copies.map(\.deliveryID),
                  reply.results.allSatisfy({ [204, 409, 429, 500, 503].contains($0.status) })
            else { throw Relay.Failure.invalidResponse }
            try await vault.transaction { state in
                try state.requireCurrentAccount(account)
                guard var current = state.videoOutbox[id], current.messageID == send.messageID else { return }
                current.admitted = true
                for (copy, result) in zip(send.copies, reply.results) {
                    switch result.status {
                    case 204: current.progress.finish(copy.peer.id, status: .sent)
                    case 409: current.progress.finish(copy.peer.id, status: .failed)
                    default: break
                    }
                }
                if current.progress.queued > 0 {
                    let quota = reply.results.contains { $0.status == 429 }
                    current.retry.wait(now: clock.milliseconds, minimum: quota ? 60_000 : 2_000)
                }
                state.updateVideo(id, send: current)
            }
        }
    }

    private func download(_ id: UUID, item: VideoReceive, account: Account, client: Relay, clock: SyncTime,
                          ready: Set<UUID>) async throws {
        guard let manifest = item.envelope.videoManifest else { throw Relay.Failure.invalidResponse }
        let files = try vault.videoFiles
        guard try await vault.transaction({ state -> Bool in
            guard try item.authorized(in: state, account: account, now: clock.milliseconds, ready: ready),
                  state.videoInbox[id]?.receipt == item.receipt
            else { state.discardDownload(id); return false }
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
                guard try item.authorized(in: state, account: account, now: clock.milliseconds, ready: ready),
                      state.videoInbox[id]?.receipt == item.receipt
                else { state.discardDownload(id); return false }
                try files.stage(bytes, index: part.index, for: manifest, assetID: id)
                state.videoInbox[id]?.retry = VideoRetry()
                return true
            }
            guard staged, missing.count == 1 else { return }
        }
        do {
            try await vault.acceptDownload(id, account: account, clock: clock, ready: ready)
        } catch {
            // Existing staging files and envelopes are immutable. Discard a
            // bad set so the next listing can supply a corrected copy. Keep
            // verified parts after cancellation, low space or a write failure.
            if error is VideoParts.Failure || error is VideoDescriptor.Failure ||
                error is DecodingError || error is Relay.Failure || error is ChatPacket.Failure {
                try await vault.transaction {
                    try $0.requireCurrentAccount(account)
                    try $0.rejectDownload(id, now: clock.milliseconds, invalidEnvelope: !(error is VideoParts.Failure))
                }
            }
            throw error
        }
        try await vault.inspect { state, _ in try state.requireCurrentAccount(account) }
        _ = try await client.post(.ack, ["deliveryID": item.deliveryID.relayID], as: Empty.self)
    }
}
