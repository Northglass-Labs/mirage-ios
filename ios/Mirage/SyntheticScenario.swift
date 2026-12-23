#if DEBUG
@preconcurrency import AVFoundation
import SwiftUI
import Synchronization
import SignalKit

enum SyntheticScenario: String {
    case welcome, setupRetry, denied, capture, received, blocked, chats, mixed, replays, history
    case groupCreator, groupMember, groupOffline, groupNames
    case friendOpen, friendExpired, friendChanged, friendDraft, friendInvites, friendRequests, groupLinked
    case friendSelf, friendUnenrolled, friendViewer, friendWhileAdding, friendVideo
    case friendReplacement, friendInvalidReplacement, friendRetry, friendReconnect

    case groupLake, groupChanging, groupMedia, groupFail, groupLong
    case videoDenied, videoLens, videoLimit, videoLegacy, videoRetry, videoPhotoOnly
    case videoMicrophoneFailure, videoSupportChanged

    private var withGroup: Bool { rawValue.hasPrefix("group") }
    private var duplicateNames: Bool { self == .groupNames || self == .groupLong }
    private var title: String {
        switch self {
        case .groupLong: "The long weekend at the lake with friends and family"
        case .groupLake, .groupChanging, .groupMedia, .groupFail: "Lake trip"
        default: "Moonrise"
        }
    }

    static var requested: Self? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-mirage-ui") else { return nil }
        return args.dropFirst(index+1).first.flatMap(Self.init) ?? .welcome
    }

    @MainActor func session(namespace: UUID = UUID()) async throws -> Session {
        let vault = try Vault(namespace: namespace)
        let groups = SyntheticGroups(scenario: self)
        let requesters = try self == .friendRequests ? [
            UUID(uuidString: "AB12001A-0000-4000-8000-000000000001")!: Vault(namespace: UUID()),
            UUID(uuidString: "EF34001B-0000-4000-8000-000000000002")!: Vault(namespace: UUID())
        ] : [:]
        let retryID = UUID()
        let retryKey = try self == .friendRetry ? SignalEngine(id: retryID, records: .init(), pins: [:]).bootstrap() : nil
        let failOnce = Mutex(true)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { request in
            if request.url?.lastPathComponent == "enroll" {
                if self == .setupRetry, failOnce.withLock({ value in
                    defer { value = false }
                    return value
                }) { return (429, Data()) }
                let enrollment = try JSONDecoder().decode(Pairing.Enrollment.self, from: request.httpBody ?? Data())
                return (201, try JSONEncoder().encode(Pairing.Device(id: enrollment.id)))
            }
            if request.url?.lastPathComponent == "claim", let retryKey {
                let interrupted = failOnce.withLock { value in
                    defer { value = false }
                    return value
                }
                if interrupted { throw URLError(.timedOut) }
                return (200, try JSONEncoder().encode(retryKey))
            }
            if request.url?.lastPathComponent == "send", !requesters.isEmpty {
                let envelope = try JSONDecoder().decode(Envelope.self, from: request.httpBody ?? Data())
                if let peer = UUID(uuidString: envelope.recipient), let remote = requesters[peer],
                   let id = UUID(uuidString: envelope.deliveryID),
                   let decision = try await vault.inspect({ state, _ in state.friendOutbox[id] }) {
                    if let receipt = try await Self.receive(decision, at: remote) {
                        _ = try await Self.receive(receipt, at: vault)
                    }
                }
            }
            return switch request.url?.lastPathComponent {
            case "send", "publish": (204, Data())
            case "list": (200, Data(#"{"entries":[]}"#.utf8))
            case "count": (200, Data(#"{"count":20}"#.utf8))
            default: try await groups.handle(request, offline: self == .groupOffline)
            }
        }
        if ![.welcome, .setupRetry, .friendUnenrolled].contains(self) {
            let me = UUID()
            let names = withGroup ?
                ["Maya Chen", "River", "Zoe Kim", "Alex Morgan", "Leo Park"] +
                    (self == .groupMember || duplicateNames ? ["River"] : []) :
                self == .chats ?
                ["River", "Maya Chen", "Alex Morgan", "Nia Brooks", "Oliver Reed", "Zoe Kim", "Iris Patel", "Leo Park"] :
                self == .friendReplacement || self == .friendInvalidReplacement ? ["First", "Second"] :
                self == .friendRequests || self == .friendSelf ? [] : ["River"]
            let peers = names.indices.map { index in
                if self == .friendReplacement || self == .friendInvalidReplacement {
                    return index == 0 ? UUID(uuidString: "AB12001A-0000-4000-8000-000000000001")!
                        : UUID(uuidString: "EF34001B-0000-4000-8000-000000000002")!
                }
                // Two verified friends with matching seven-character prefixes.
                if self.duplicateNames, index == 1 { return UUID(uuidString: "AB12001A-0000-4000-8000-000000000001")! }
                if self.duplicateNames, index == 5 { return UUID(uuidString: "AB12001B-0000-4000-8000-000000000002")! }
                return UUID()
            }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            try await vault.transaction { state in
                let bundles = try peers.map { try SignalEngine(id: $0, records: SignalRecords(), pins: [:]).bootstrap() }
                let pins = Dictionary(uniqueKeysWithValues: zip(peers, bundles.map(\.identityKey)))
                let own = SignalEngine(id: me, records: SignalRecords(), pins: pins)
                let card = try Card(id: me, identityKey: own.bootstrap().identityKey)
                for (id, bundle) in zip(peers, bundles) {
                    try own.establish(bundle)
                    state.contacts[id] = Contact(card: Card(id: id, identityKey: bundle.identityKey),
                        isFriend: true, localVerified: self != .denied, remoteVerified: self != .denied)
                }
                state.records = try own.records()
                state.account = Account(card: card, credential: Data(repeating: 0, count: 32), pending: [])
                state.friendNames = Dictionary(uniqueKeysWithValues: zip(peers, names))
                if [.friendOpen, .friendExpired, .friendDraft].contains(self) {
                    state.contacts[peers[0]] = Contact(card: state.contacts[peers[0]]!.card)
                    state.friendNames = nil
                }
                if self == .friendReplacement || self == .friendInvalidReplacement {
                    for id in peers { state.contacts[id] = Contact(card: state.contacts[id]!.card) }
                    state.friendNames = nil
                }
                if self == .friendReconnect {
                    state.contacts[peers[0]] = Contact(card: state.contacts[peers[0]]!.card, isFriend: true, linkConsent: UUID())
                }
                if self == .friendChanged { state.suspend(peers[0]) }
                if self == .groupLinked {
                    state.contacts[peers[1]] = Contact(card: state.contacts[peers[1]]!.card,
                                                       isFriend: true, linkConsent: UUID())
                }
                if self.withGroup {
                    state.contacts[peers[4]]?.remoteVerified = false
                    if self == .groupMember {
                        state.contacts[peers[5]] = Contact(card: state.contacts[peers[5]]!.card)
                    }
                    if self == .groupOffline { state.contacts[peers[1]]?.remoteVerified = false }
                    let id = UUID()
                    let creator = self == .groupMember ? peers[0] : me
                    let other = self == .groupMember ? peers[5] : peers[1]
                    var cards = [card, state.contacts[peers[0]]!.card, state.contacts[other]!.card]
                    if self == .groupLong { cards.append(state.contacts[peers[5]]!.card) }
                    let members = cards.map { GroupMember(card: $0, period: UUID()) }
                    let roster = GroupAudience(id: id, revision: 1, members: members, policy: .initial)
                    let intro = GroupIntroduction(creator: creator, recipient: me, title: self.title, roster: roster)
                    state.groups[id] = GroupState(title: intro.title, creator: creator, roster: roster, introduction: intro)
                    state.record(.text("Private test message"), id: UUID(), peer: peers[0], issuedAt: now - 60_000,
                                 outgoing: false, policy: .initial)
                    let message = GroupMessageContext(groupID: id, revision: 1, messageID: UUID(),
                                                      sender: members[1], owner: members[0])
                    let body = self.title == "Moonrise" ? "Private test message" : "Meet at the dock at sunset?"
                    state.recordGroup(.text(body), context: message, id: UUID(),
                                      issuedAt: now - 180_000, policy: .initial)
                    let older = UUID()
                    state.record(.text("Private test message"), id: older, peer: peers[1], issuedAt: now - 540_000,
                                 outgoing: true, policy: .initial)
                    state.history[older]?.status = .sent
                }
                if self == .chats {
                    state.contacts[peers[7]]?.remoteVerified = false
                    for (index, minutes) in [(1, 0), (1, 2), (6, 40_320)] {
                        let id = UUID()
                        state.record(.text("Private test message"), id: id, peer: peers[index],
                                     issuedAt: now - Int64(minutes) * 60_000, outgoing: false, policy: .initial)
                        if index != 1 { state.markSeen(id, at: Date()) }
                    }
                    for (index, minutes) in [(3, 37), (5, 540)] {
                        let id = UUID()
                        state.record(.video(retention: .once, playback: .once, durationMS: 8_000),
                                     id: id, peer: peers[index], issuedAt: now - Int64(minutes) * 60_000,
                                     outgoing: true, policy: nil, temporaryExpiry: Date() + 3_600)
                        state.history[id]?.status = .sent
                        if index == 3 { state.history[id]?.openedBy = [peers[index]] }
                    }
                }
                if self == .mixed || self == .history {
                    let texts = self == .mixed ? [
                        "Did you make it to the lake?", "Just in time for moonrise 🌙",
                        "How’s the water?", "Save me a spot!"
                    ] : ["Any plans for tomorrow?"] + (1...16).map { "Trail marker \($0)" } + ["Almost there"]
                    let minutes = self == .mixed ? [12, 9, 6, 1] : Array((1...texts.count).reversed())
                    for (index, text) in texts.enumerated() {
                        let id = UUID()
                        let outgoing = self == .mixed ? index != 1 : !index.isMultiple(of: 2)
                        state.record(.text(text), id: id, peer: peers[0], issuedAt: now - Int64(minutes[index]) * 60_000,
                                     outgoing: outgoing, policy: .initial)
                        if outgoing { state.history[id]?.status = .sent }
                    }
                }
            }
            if withGroup {
                let group = try await vault.inspect { state, _ in state.groups.values.first! }
                await groups.seed(group)
                if self == .groupMedia {
                    try await addPhoto(vault, from: peers[0], to: me, time: now - 120_000,
                                       outgoing: false, group: group.roster)
                    try await addPhoto(vault, from: peers[1], to: me, time: now - 85_000,
                                       outgoing: false, seconds: 3, group: group.roster)
                    try await addPhoto(vault, from: peers[0], to: me, time: now - 30_000,
                                       outgoing: false, seconds: 10, retention: .replay, group: group.roster)
                }
            }
            if self == .received || self == .blocked || self == .chats || self == .friendViewer {
                try await addPhoto(vault, from: peers[0], to: me, time: now - 420_000, outgoing: false)
            }
            if self == .chats {
                try await addPhoto(vault, from: me, to: peers[2], time: now - 960_000, outgoing: true)
                try await addPhoto(vault, from: me, to: peers[4], time: now - 4_080_000, outgoing: true, opened: true)
            }
            if self == .mixed {
                try await addPhoto(vault, from: peers[0], to: me, time: now - 600_000, outgoing: false)
                try await addPhoto(vault, from: peers[0], to: me, time: now - 180_000, outgoing: false, seconds: 3)
            }
            if self == .replays {
                for offset: Int64 in [120_000, 60_000] {
                    try await addPhoto(vault, from: peers[0], to: me, time: now - offset,
                                       outgoing: false, retention: .replay)
                }
            }
        }
        let camera = Camera()
        camera.synthetic = self
        let session = Session(vault: vault, relay: relay, camera: camera)
        let now = session.friendTime
        switch self {
        case .friendReplacement, .friendInvalidReplacement:
            let cards = try await vault.inspect { state, _ in
                state.contacts.values.map(\.card).sorted { $0.id.uuidString < $1.id.uuidString }
            }
            session.openFriendLink(try FriendLink(issuer: cards[0], now: now).url(origin: relay.base))
            let second = try FriendLink(issuer: cards[1], now: now).url(origin: relay.base)
            openWhenReady(self == .friendReplacement ? second : relay.base, session: session)
        case .friendRetry:
            let card = Card(id: retryID, identityKey: retryKey!.identityKey)
            session.openFriendLink(try FriendLink(issuer: card, now: now).url(origin: relay.base))
        case .friendOpen, .friendChanged, .friendExpired, .friendDraft, .friendReconnect:
            if self == .friendDraft {
                session.draft = try await Draft.prepare(Self.jpeg(), framing: CGSize(width: 390, height: 844))
            }
            let issuer = try await vault.inspect { state, _ in state.contacts.values.first!.card }
            let link = try FriendLink(issuer: issuer, now: self == .friendExpired ? now - FriendLink.lifetime : now)
            session.openFriendLink(try link.url(origin: relay.base))
        case .friendInvites:
            _ = try await session.pairing.issueLink(now: now, label: "Lake trip")
        case .friendSelf:
            session.openFriendLink(try await session.pairing.issueLink(now: now))
        case .friendUnenrolled:
            session.openFriendLink(try Self.exampleLink(origin: relay.base, now: now))
        case .friendViewer, .friendWhileAdding, .friendVideo:
            openWhenReady(try Self.exampleLink(origin: relay.base, now: now), session: session)
        case .friendRequests:
            for (id, remote) in requesters {
                let first = id.uuidString.hasPrefix("AB")
                let url = try await session.pairing.issueLink(now: first ? now : now - 180_000,
                                                              label: first ? "Lake trip" : "Book club")
                try await Self.claim(url, id: id, remote: remote, issuer: vault, origin: relay.base, now: now)
            }
        default: break
        }
        return session
    }

    @MainActor private func openWhenReady(_ url: URL, session: Session) {
        let ready = withObservationTracking {
            if self == .friendViewer { return session.viewer.isPresenting }
            if self == .friendVideo { return session.captureID != nil }
            let screen: Screen = self == .friendWhileAdding ? .add : .reviewLink
            return session.path == [screen] && !session.active
        } onChange: { [weak session] in
            Task { @MainActor in
                if let session { openWhenReady(url, session: session) }
            }
        }
        if ready { session.openFriendLink(url) }
    }

    private static func exampleLink(origin: URL, now: Int64) throws -> URL {
        let id = UUID()
        let key = try SignalEngine(id: id, records: SignalRecords(), pins: [:]).bootstrap().identityKey
        return try FriendLink(issuer: Card(id: id, identityKey: key), now: now).url(origin: origin)
    }

    // Only substitute transport. Each synthetic requester owns an independent
    // Signal session and returns the real acknowledgement after acceptance.
    private static func claim(_ url: URL, id: UUID, remote: Vault, issuer: Vault, origin: URL, now: Int64) async throws {
        let bundle = try await issuer.transaction { state in
            let engine = SignalEngine(id: try state.enrolled().card.id, records: state.records, pins: [:])
            let bundle = try engine.bootstrap()
            state.records = try engine.records()
            return bundle
        }
        try await remote.transaction { state in
            let engine = SignalEngine(id: id, records: SignalRecords(), pins: [:])
            let card = try Card(id: id, identityKey: engine.bootstrap().identityKey)
            state.account = Account(card: card, credential: Data(repeating: 0, count: 32), pending: [])
            state.records = try engine.records()
        }
        let relay = try Relay(base: origin) { _ in (200, try JSONEncoder().encode(bundle)) }
        let pairing = Pairing(vault: remote, relay: relay)
        let link = try await pairing.previewLink(url, now: now)
        try await pairing.request(link, name: "River")
        let request = try await remote.inspect { state, _ in state.friendOutbox.values.first! }
        _ = try await receive(request, at: issuer)
    }

    private static func receive(_ item: FriendDelivery, at vault: Vault) async throws -> FriendDelivery? {
        try await vault.transaction { state in
            guard try state.receiveFriendControl(item.packet, from: item.owner.id, delivery: item.deliveryID,
                                                  expiry: item.expiresAt, now: Int64(Date().timeIntervalSince1970 * 1000))
            else { throw Pairing.Failure.invalidInvite }
            return state.friendOutbox.values.first { $0.requestID == item.requestID }
        }
    }

    @MainActor private func addPhoto(_ vault: Vault, from sender: UUID, to recipient: UUID,
                                     time: Int64, outgoing: Bool, seconds: Int? = nil,
                                     retention: Retention = .saved, group: GroupAudience? = nil,
                                     opened: Bool = false) async throws {
        let photo = try PhotoCodec.prepare(Self.jpeg())
        let snap = try Snap(senderID: sender, recipientID: recipient, issuedAt: time,
                            digest: photo.digest, key: photo.key, seconds: seconds, retention: retention,
                            groupID: group?.id)
        let asset = UUID()
        try await vault.transaction(staging: photo.ciphertext, id: asset) { state in
            if let group, let author = group.member(sender), let me = group.member(recipient) {
                let context = GroupMessageContext(groupID: group.id, revision: group.revision,
                                                  messageID: snap.messageID, sender: author, owner: me)
                state.recordGroup(.photo(retention: retention, seconds: seconds), context: context, id: asset,
                                  issuedAt: time, policy: snap.policy, photo: snap)
            } else {
                state.recordPhoto(StoredPhoto(snap: snap, assetID: asset), outgoing: outgoing)
            }
            if outgoing { state.history[asset]?.status = .sent }
            if opened { state.history[asset]?.openedBy = [recipient] }
            if self == .blocked {
                state.record(.text("Private test message"), id: UUID(), peer: sender,
                             issuedAt: time + 1, outgoing: false, policy: .initial)
                state.suspend(sender)
            }
        }
    }

    @MainActor static func jpeg() throws -> Data {
        let renderer = ImageRenderer(content: Horizon().frame(width: 720, height: 1080))
        guard let bytes = renderer.uiImage?.jpegData(compressionQuality: 0.9) else {
            throw PhotoCodec.Failure.invalidImage
        }
        return bytes
    }

    // Replace only the camera and microphone. Exercise the real writer,
    // validation, player, muted export, protected storage and send queue.
    static func movie(_ files: VideoFiles, quality: VideoQuality, audio: Bool,
                      untilLimit: Bool = false) async throws -> VideoDraft {
        let writer = try VideoRecorder(files: files, quality: quality, audio: audio, angle: 90, front: false)
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        // One immutable pixel buffer is enough for a static scene. Emit a real
        // sample for every frame and let the production writer decide when to stop.
        var buffer: CVPixelBuffer?
        let pixelFormat = untilLimit ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        guard CVPixelBufferCreate(nil, quality.width, quality.height, pixelFormat,
                                  options, &buffer) == kCVReturnSuccess, let buffer else {
            throw VideoCaptureError.invalid
        }
        if untilLimit {
            // A flat slate in the camera's native format keeps the full-minute
            // simulator run independent of RGB conversion and scene complexity.
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw VideoCaptureError.invalid }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            for plane in 0..<2 {
                guard let bytes = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { throw VideoCaptureError.invalid }
                let count = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
                memset(bytes, plane == 0 ? 80 : 128, count)
            }
        } else {
            let source = try await MainActor.run {
                guard let image = ImageRenderer(content: Horizon().frame(width: 540, height: 960)).cgImage
                else { throw VideoCaptureError.invalid }
                return image
            }
            let image = CIImage(cgImage: source).oriented(.left)
            let scale = CGFloat(quality.width) / image.extent.width
            CIContext().render(image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)), to: buffer)
        }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                           formatDescriptionOut: &format) == noErr, let format
        else { throw VideoCaptureError.invalid }
        var index = 0
        repeat {
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + .seconds(5)
            while !writer.videoReady || !writer.audioReady {
                guard ContinuousClock.now < deadline else { throw VideoCaptureError.interrupted }
                try await Task.sleep(for: .milliseconds(1))
            }
            let timestamp = CMTime(value: Int64(index), timescale: Int32(quality.fps))
            let timing = CMSampleTimingInfo(duration: quality.frameInterval, presentationTimeStamp: timestamp,
                                            decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing)
            let reachedLimit = try writer.appendVideo(sample)
            if audio { try writer.appendAudio(sound(at: timestamp, count: 48_000 / quality.fps)) }
            if reachedLimit { break }
            index += 1
        } while untilLimit || index < quality.fps / 5
        return try await writer.finish()
    }

    private static func sound(at start: CMTime, count: Int) throws -> CMSampleBuffer {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                         channels: 1, interleaved: true),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count)),
              let channel = pcm.int16ChannelData?[0] else { throw VideoCaptureError.invalid }
        pcm.frameLength = UInt32(count)
        for i in 0..<count {
            let time = start.seconds + Double(i) / 48_000
            channel[i] = Int16(300 * sin(time * 440 * 2 * .pi))
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                         presentationTimeStamp: start, decodeTimeStamp: .invalid)
        var size = 2
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                   makeDataReadyCallback: nil, refcon: nil,
                                   formatDescription: format.formatDescription, sampleCount: count,
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample, CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                  blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { throw VideoCaptureError.invalid }
        return sample
    }
}
#endif
