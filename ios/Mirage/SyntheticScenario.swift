#if DEBUG
@preconcurrency import AVFoundation
import PencilKit
import SwiftUI
import Synchronization
import SignalKit

enum SyntheticScenario: String {
    case welcome, setupRetry, denied, capture, received, blocked, chats, mixed, replays, history
    case groupCreator, groupMember, groupOffline, groupNames
    case friendOpen, friendExpired, friendChanged, friendDraft, friendInvites, friendRequests, groupLinked
    case friendSelf, friendUnenrolled, friendViewer, friendWhileAdding, friendVideo
    case friendReplacement, friendInvalidReplacement, friendRetry, friendReconnect, username, friendAsked

    case reactions, groupReactions, receipts, groupReceipts, saved, savedVideo
    case libraryEmpty, library, libraryFailed
    case stories, storiesFirst
    case groupLake, groupChanging, groupMedia, groupFail, groupLong
    case videoDenied, videoLens, videoLimit, videoSoundLost, videoLegacy, videoRetry, videoPhotoOnly
    case videoMicrophoneFailure, videoSupportChanged, videoBuild6
    case videoLight, videoLightDenied, videoLandscape, videoLandscapeLight

    private var withGroup: Bool { rawValue.hasPrefix("group") }
    private var withStories: Bool { self == .stories || self == .storiesFirst }
    private var withChats: Bool { self == .chats || withStories }
    private var withLibrary: Bool { [.libraryEmpty, .library, .libraryFailed].contains(self) }
    private var duplicateNames: Bool { self == .groupNames || self == .groupLong }
    private var title: String {
        switch self {
        case .groupLong: "The long weekend at the lake with friends and family"
        case .groupLake, .groupChanging, .groupMedia, .groupFail, .groupReactions, .groupReceipts: "Lake trip"
        default: "Moonrise"
        }
    }

    /// What the generated camera films, and how the phone is held.
    struct Footage {
        var landscape = false
        var light = false
        var angle: CGFloat { landscape ? 0 : 90 }
    }

    var footage: Footage {
        Footage(landscape: self == .videoLandscape || self == .videoLandscapeLight,
                light: [.videoLight, .videoLightDenied, .videoLandscapeLight].contains(self))
    }

    func videoQualities(front: Bool) -> Set<VideoQuality> {
        switch self {
        case .videoPhotoOnly: front ? [.hd30] : []
        case .videoLimit: [.hd30]
        case .videoLens where front: [.hd30]
        default: [.uhd30, .hd30]
        }
    }

    static var requested: Self? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-mirage-ui") else { return nil }
        return args.dropFirst(index+1).first.flatMap(Self.init) ?? .welcome
    }

    @MainActor func session(namespace: UUID = UUID(),
                            capacity: @escaping VideoFiles.Capacity = VideoFiles.capacity) async throws -> Session {
        let vault = try Vault(namespace: namespace, videoCapacity: capacity)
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
            // Long enough for a picture.
            if Self.opened == "loading", request.url?.lastPathComponent == "list" { try await Task.sleep(for: .seconds(15)) }
            return switch request.url?.lastPathComponent {
            case "send", "publish": (204, Data())
            case "list": (200, Data(#"{"entries":[]}"#.utf8))
            case "count": (200, Data(#"{"count":20}"#.utf8))
            // The one whom the demo doesn't know to have stories hasn't updated yet.
            case "video-capability" where withStories && String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(#""version":3"#):
                (200, Data(#"{"supported":[]}"#.utf8))
            default: try await groups.handle(request, offline: self == .groupOffline)
            }
        }
        if self != .welcome, self != .setupRetry, self != .friendUnenrolled {
            try await vault.transaction { state in
                if self != .username { try state.setUsername("Sam", now: 1) }
            }
            let me = UUID()
            let names = withGroup ?
                ["Maya Chen", "River", "Zoe Kim", "Alex Morgan", "Leo Park"] +
                    (self == .groupMember || duplicateNames ? ["River"] : []) :
                withChats ?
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
                    try own.establish(bundle, now: now)
                    state.contacts[id] = Contact(card: Card(id: id, identityKey: bundle.identityKey),
                        isFriend: true, localVerified: self != .denied, remoteVerified: self != .denied)
                }
                state.records = try own.records()
                state.account = Account(card: card, credential: Data(repeating: 0, count: 32), pending: [])
                state.friendNames = Dictionary(uniqueKeysWithValues: zip(peers, names))
                if self == .username { state.friendRequestName = "Sam" }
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
                    if self == .groupReceipts { state.groups[id]?.icon = GroupEmoji(emoji: "⛵️", at: now) }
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
                if withChats {
                    state.contacts[peers[7]]?.remoteVerified = false
                    for (index, minutes) in [(1, 0), (1, 2), (6, 40_320)] {
                        let id = UUID()
                        state.record(.text("Private test message"), id: id, peer: peers[index],
                                     issuedAt: now - Int64(minutes) * 60_000, outgoing: false, policy: .initial)
                        if index != 1 { state.markSeen(id, at: Date()) }
                    }
                    for (index, minutes) in [(3, 37), (5, 540)] {
                        let id = UUID()
                        state.record(.video(retention: .replay, playback: .once, durationMS: 8_000),
                                     id: id, peer: peers[index], issuedAt: now - Int64(minutes) * 60_000,
                                     outgoing: true, policy: nil, temporaryExpiry: Date() + 3_600)
                        state.history[id]?.status = .sent
                        if index == 3 { state.history[id]?.openedBy = [peers[index]] }
                    }
                }
                if self == .mixed || self == .history || self.withLibrary {
                    let texts = self != .history ? [
                        "Did you make it to the lake?", "Just in time for moonrise 🌙",
                        "How’s the water?", "Save me a spot!"
                    ] : ["Any plans for tomorrow?"] + (1...16).map { "Trail marker \($0)" } + ["Almost there"]
                    let minutes = self != .history ? [12, 9, 6, 1] : Array((1...texts.count).reversed())
                    for (index, text) in texts.enumerated() {
                        let id = UUID()
                        let outgoing = self != .history ? index != 1 : !index.isMultiple(of: 2)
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
            if [.reactions, .groupReactions, .receipts, .groupReceipts].contains(self) {
                try await addReactions(vault, me: me, peers: peers, now: now)
            }
            if self == .receipts || self == .groupReceipts {
                try await addReceipts(vault, me: me, peers: peers, now: now)
            }
            if self == .received || self == .blocked || withChats || self == .friendViewer {
                try await addPhoto(vault, from: peers[0], to: me, time: now - 420_000, outgoing: false)
            }
            if withChats {
                try await addPhoto(vault, from: me, to: peers[2], time: now - 960_000, outgoing: true)
                try await addPhoto(vault, from: me, to: peers[4], time: now - 4_080_000, outgoing: true, opened: true)
            }
            if withStories { try await addStories(vault, me: me, peers: peers, now: now) }
            if self == .mixed {
                try await addPhoto(vault, from: peers[0], to: me, time: now - 600_000, outgoing: false)
                try await addPhoto(vault, from: peers[0], to: me, time: now - 180_000, outgoing: false, seconds: 3)
            }
            if self == .saved {
                try await addPhoto(vault, from: me, to: peers[0], time: now - 600_000, outgoing: true, opened: true)
                try await vault.transaction { state in
                    state.record(.savedNotice(.photo), id: UUID(), peer: peers[0], issuedAt: now - 60_000,
                                 outgoing: false, policy: nil)
                }
            }
            if self == .savedVideo { try await addVideo(vault, from: peers[0], time: now - 600_000) }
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
            let link = try FriendLink(issuer: issuer, username: "River", now: self == .friendExpired ? now - FriendLink.lifetime : now)
            session.openFriendLink(try link.url(origin: relay.base))
        case .friendAsked:
            let card = Card(id: UUID(), identityKey: Data(repeating: 1, count: 33)), now = session.friendTime
            try await vault.transaction { state in
                let me = try state.enrolled().card
                state.pendingFriendRequests = [card.id: PendingFriendRequest(
                    id: card.id, inviteID: nil, issuer: card, requester: me, peerGeneration: UUID(), challengeDigest: Data(),
                    issuedAt: now, expiresAt: now + FriendLink.lifetime, name: "Sam", named: 1)]
                state.adopt(hearsay: "Maya Chen", for: card.id)
            }
            session.page = .chats
        case .friendInvites:
            _ = try await session.pairing.issueLink(now: now, note: "Lake trip")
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
                                                              note: first ? "Lake trip" : "Book club")
                try await Self.claim(url, id: id, remote: remote, issuer: vault, origin: relay.base, now: now)
            }
        case .libraryEmpty, .library, .libraryFailed:
            session.page = .chats
            session.path = [.conversation(try await vault.inspect { state, _ in state.contacts.keys.first! })]
            fillLibrary(session)
        case .saved, .savedVideo, .receipts:
            session.page = .chats
            session.path = [.conversation(try await vault.inspect { state, _ in state.contacts.keys.first! })]
        case .groupReceipts:
            session.page = .chats
            session.path = [.conversation(.group(try await vault.inspect { state, _ in state.groups.keys.first! }))]
        default: break
        }
        await Self.show(in: session)
        return session
    }

    /// `-mirage-open` starts on another screen, for a screenshot.
    static var opened: String? {
        let args = ProcessInfo.processInfo.arguments
        return args.firstIndex(of: "-mirage-open").flatMap { args.dropFirst($0 + 1).first }
    }

    @MainActor private static var hasShownThumbnail = false

    /// `-mirage-open thumbnail` opens the first photo or video in a chat and closes it again, for a recording.
    @MainActor static func showThumbnail(in session: Session, open: () -> Void) async {
        guard opened == "thumbnail", !hasShownThumbnail else { return }
        hasShownThumbnail = true
        do {
            try await Task.sleep(for: .seconds(4))
            open()
            try await Task.sleep(for: .seconds(3))
            session.closeSnap()
        } catch {}
    }

    @MainActor private static func show(in session: Session) async {
        guard let screen = opened else { return }
        await session.refresh()
        session.page = .chats
        let friend = session.inbox.friends.first?.id, group = session.inbox.groups.first?.id
        switch screen {
        case "add": session.path = [.add]
        case "settings", "username", "emoji": session.path = [.settings]
        case "draw", "drawn", "sendto":
            guard let photo = try? await Draft.prepare(jpeg(), framing: UIScreen.main.bounds.size) else { return }
            session.draft = photo
            session.captionDraft.type("Lake day")
            session.captionDraft.finish()
            let screen = CGRect(origin: .zero, size: UIScreen.main.bounds.size)
            session.drawingDraft.draw(PKDrawing(strokes: (0..<4).map { index in
                PKStroke(ink: PKInk(.monoline, color: DrawingDraft.colors[index + 2].value), path: PKStrokePath(controlPoints: (0...60).map {
                    let place = CGPoint(x: 60 + 4.5 * Double($0), y: 250 + 90 * Double(index) + 40 * sin(Double($0) / 6))
                    return PKStrokePoint(location: place, timeOffset: 0, size: CGSize(width: DrawingCanvas.inkWidth, height: DrawingCanvas.inkWidth),
                                         opacity: 1, force: 1, azimuth: 0, altitude: 1)
                }, creationDate: .now))
            }), on: screen, limit: nil)
            if self.opened == "draw" { session.drawingDraft.start() }
        case "reviewcamera", "sendtofriend", "sendtogroup", "sendtostory":
            session.page = .camera
            session.draft = try? await Draft.prepare(jpeg(), framing: UIScreen.main.bounds.size)
        case "reviewphoto", "reviewvideo":
            guard let friend else { return }
            session.path = [.conversation(.direct(friend))]
            Task {
                for _ in 0..<50 where !session.isViewing(friend) { try? await Task.sleep(for: .milliseconds(100)) }
                session.capture(for: friend)
                // The camera starts first, and what it took belongs to that start.
                try? await Task.sleep(for: .seconds(1))
                if screen == "reviewvideo" {
                    guard let files = try? session.pairing.vault.videoFiles,
                          let clip = try? await movie(files, quality: .hd30, audio: true) else { return }
                    session.finishCapture(clip, generation: session.camera.generation)
                } else if let photo = try? await Draft.prepare(jpeg(), framing: UIScreen.main.bounds.size) {
                    session.finishCapture(photo, generation: session.camera.generation)
                }
            }
        case "zoom":
            session.page = .camera
            Task {
                for _ in 0..<30 where session.camera.state != .ready { try? await Task.sleep(for: .milliseconds(100)) }
                session.camera.pinch(to: 1.7)
            }
        case "alert": session.alert = "This is what a message from Mirage looks like."
        case "problem": session.alert = "Couldn’t create a link. Check your connection and storage, then try again."
        case "stories": session.page = .stories
        case "storysettings": session.path = [.settings]
        case "storyaudience": session.path = [.settings, .storyAudience]
        case "loading":
            // A notification was tapped, and what it was about hasn't come yet.
            Task {
                for _ in 0..<30 where !session.active { try? await Task.sleep(for: .milliseconds(100)) }
                if let friend { session.open(PushNames.Note(sender: friend, media: false)) }
            }
        case "storychat":
            session.path = session.inbox.friends.first { $0.name == "Nia Brooks" }.map { [.conversation(.direct($0.id))] } ?? []
        case "story", "mystory", "chatstory", "poststory", "viewers", "answer":
            session.page = screen == "chatstory" ? .chats : .stories
            Task {
                for _ in 0..<30 where !session.active { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(1))
                if screen == "poststory" {
                    session.addToStory()
                    session.draft = try? await Draft.prepare(jpeg(), framing: UIScreen.main.bounds.size)
                    return
                }
                guard let reel = ["mystory", "viewers"].contains(screen) ? session.shelf.mine : session.shelf.friends.first else { return }
                // It stays for the picture.
                session.stories.photoTime = .seconds(60)
                session.openStory(of: reel.author, from: screen == "chatstory" ? .chats : .stories)
            }
        case "camera": session.page = .camera
        case "return":
            session.page = .camera
            Task {
                for page in [HomePage.chats, .camera] {
                    try? await Task.sleep(for: .seconds(2))
                    withAnimation(.snappy) { session.page = page }
                }
            }
        case "later":
            session.page = .camera
            Task {
                try? await Task.sleep(for: .seconds(6))
                withAnimation { session.page = .chats }
            }
        case "half", "halfway":
            // Between two pages, as while swiping. From the camera or from Chats.
            if screen == "halfway" { session.page = .camera }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                @MainActor func pager(in view: UIView) -> UIScrollView? {
                    if let scroll = view as? UIScrollView, scroll.isPagingEnabled { return scroll }
                    for inner in view.subviews { if let found = pager(in: inner) { return found } }
                    return nil
                }
                for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                    guard let scroll = scene.windows.compactMap({ pager(in: $0) }).first else { continue }
                    scroll.contentOffset.x = scroll.bounds.width * (screen == "half" ? 0.4 : 0.6)
                }
            }
        case "newgroup", "picked": session.path = [.newGroup]
        case "addmembers": session.path = group.map { [.addMembers($0)] } ?? []
        case "inperson": session.path = [.add, .inPerson]
        case "chat", "receipt", "menu": session.path = friend.map { [.conversation(.direct($0))] } ?? []
        case "group", "grouprecipients": session.path = group.map { [.conversation(.group($0))] } ?? []
        // Their pages open the sheet.
        case "timer": session.path = friend.map { [.conversation(.direct($0)), .profile($0)] } ?? []
        case "grouptimer": session.path = group.map { [.conversation(.group($0)), .groupDetails($0)] } ?? []
        case "profile": session.path = friend.map { [.profile($0)] } ?? []
        case "number": session.path = friend.map { [.profile($0)] } ?? []
        case "details": session.path = group.map { [.groupDetails($0)] } ?? []
        case "member":
            guard let group else { return }
            session.path = [.groupDetails(group)]
            // The members are known once the app is active, which waits for this.
            Task {
                for _ in 0..<30 where session.destination(for: group) == nil { try? await Task.sleep(for: .milliseconds(100)) }
                guard let people = session.destination(for: group)?.details.members,
                      let person = people.first(where: { !$0.isMe && !$0.friend }) ?? people.first(where: { !$0.isMe }) else { return }
                session.path.append(.member(group: group, peer: person.id))
            }
        default: break
        }
    }

    /// The same friends as in Chats: with something new, all seen, left out and with an old Mirage.
    @MainActor private func addStories(_ vault: Vault, me: UUID, peers: [UUID], now: Int64) async throws {
        @discardableResult func add(_ author: UUID, _ minutes: [Int64], seen: Int = 0) async throws -> [ItemReference] {
            var references: [ItemReference] = []
            for (index, minutes) in minutes.enumerated() {
                let hue = Double(author.uuid.0) + Double(index) * 80
                let scene = Horizon().frame(width: 720, height: 1560).hueRotation(.degrees(author == me ? 0 : hue))
                guard let picture = ImageRenderer(content: scene).cgImage else { throw PhotoCodec.Failure.invalidImage }
                let video = try VideoParts.seal(PhotoCodec.copy(PhotoCodec.seal(picture)), in: vault.videoFiles.staging, id: UUID())
                let issued = now - minutes * 60_000
                var story = Story(asset: video.assetID, author: author, message: UUID(), issuedAt: issued,
                                  expiresAt: issued + 86_400_000, manifest: video.manifest, key: video.key,
                                  content: StoryContent(media: .photo, preview: try PhotoCodec.preview(of: picture)))
                if index < seen { story.seenAt = now }
                if author == me {
                    story.recipients = Dictionary(uniqueKeysWithValues: peers.prefix(6).map { ($0, .sent) })
                    story.responses = Dictionary(uniqueKeysWithValues: peers.prefix(5).enumerated().map { place, peer in
                        (peer, StoryResponse(message: story.message, watchedAt: issued + Int64(place + 1) * 600_000,
                                             hearted: place % 3 == 0, revision: 1))
                    })
                }
                references.append(story.reference)
                try await vault.transaction(publishingVideo: video) { [story] in $0.stories[story.asset] = story }
            }
            return references
        }
        try await vault.transaction { state in
            state.storyPeers = Set(peers.prefix(6))
            state.storySettings.excluded = [peers[1]]
        }
        let nia = try await add(peers[3], [200, 31, 12], seen: 1)
        try await add(peers[2], [64])
        try await add(peers[0], [300, 270, 245])
        try await add(peers[4], [560], seen: 1)
        try await add(peers[5], [900, 700], seen: 2)
        guard self == .stories else { return }
        let mine = try await add(me, [240, 185])
        try await vault.transaction { state in
            let lines: [(String, Int64, Bool, ItemReference)] = [
                ("Where was this?", 100, false, mine[0]), ("The water looks perfect", 11, true, nia[2]),
                ("That one was my favorite", 5, true, ItemReference(author: peers[3], message: UUID()))
            ]
            for (text, minutes, outgoing, story) in lines {
                let id = UUID()
                state.record(.text(text), id: id, peer: peers[3], issuedAt: now - minutes * 60_000, outgoing: outgoing,
                             policy: .initial, message: UUID(), reply: story, story: true)
                if outgoing { state.history[id]?.status = .sent } else { state.markSeen(id, at: Date()) }
            }
        }
    }

    /// Opens a chat with photos already chosen. Only the system picker is skipped.
    @MainActor private func fillLibrary(_ session: Session) {
        guard self != .libraryEmpty, case .conversation(let thread) = session.path.last else { return }
        Task {
            while !session.isViewing(thread) { try? await Task.sleep(for: .milliseconds(50)) }
            session.openLibrary(for: thread)
            session.library.picking = false
            let vault = session.pairing.vault
            session.addLibrary((1...4).map { index in {
                if self == .libraryFailed, index == 2 { throw URLError(.notConnectedToInternet) }
                let source = URL.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
                defer { try? FileManager.default.removeItem(at: source) }
                try await Self.landscape(index).write(to: source)
                return try LibraryFile(copying: source, to: vault.videoFiles.scratch)
            } }, to: thread)
        }
    }

    @MainActor private static func landscape(_ index: Int) throws -> Data {
        let scene = Horizon().frame(width: 720, height: index.isMultiple(of: 2) ? 480 : 1080)
            .hueRotation(.degrees(Double(index - 1) * 70))
        guard let bytes = ImageRenderer(content: scene).uiImage?.jpegData(compressionQuality: 0.9) else {
            throw PhotoCodec.Failure.invalidImage
        }
        return bytes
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
        try await pairing.setUsername("River")
        try await pairing.request(link)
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

    /// Texts and snaps with reactions, then an unread text and an unopened snap.
    @MainActor private func addReactions(_ vault: Vault, me: UUID, peers: [UUID], now: Int64) async throws {
        let roster = try await vault.inspect { state, _ in state.groups.values.first?.roster }
        let friend = peers[0], other = roster == nil ? friend : peers[1]
        try await addPhoto(vault, from: friend, to: me, time: now - 600_000, outgoing: false, group: roster)
        try await addPhoto(vault, from: friend, to: me, time: now - 60_000, outgoing: false, seconds: 5,
                           retention: .replay, group: roster)
        try await vault.transaction { state in
            state.build7Peers = Set(peers)
            let texts: [(String, Int64, Bool)] = [
                ("Who’s in for the lake this weekend?", 540, false), ("Me! I’ll bring the canoe", 480, true),
                ("See you at the lake!", 120, false)
            ]
            for (text, seconds, outgoing) in texts {
                let id = UUID(), time = now - seconds * 1000
                if let roster, let author = roster.member(outgoing ? me : friend), let owner = roster.member(me) {
                    let context = GroupMessageContext(groupID: roster.id, revision: roster.revision, messageID: UUID(),
                                                      sender: author, owner: owner)
                    state.recordGroup(.text(text), context: context, id: id, issuedAt: time, policy: .initial)
                } else {
                    state.record(.text(text), id: id, peer: friend, issuedAt: time, outgoing: outgoing,
                                 policy: .initial, message: UUID())
                }
                if outgoing { state.history[id]?.status = .sent }
                if outgoing, let roster {
                    let others = roster.members.map(\.id).filter { $0 != me }
                    state.history[id]?.progress = GroupProgress(recipients: Dictionary(uniqueKeysWithValues: others.map { ($0, .sent) }))
                }
            }
            for item in state.history.values.sorted(by: { $0.issuedAt < $1.issuedAt })
            where item.conversation == (roster.map { .group($0.id) } ?? .direct(friend)) {
                func add(_ choices: KeyValuePairs<UUID, String>) {
                    // In a direct chat the friend is both of the others.
                    let one = Dictionary(choices.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
                    state.history[item.id]?.reactions = one.mapValues { Reaction(emoji: $0, revision: 1) }
                }
                switch item.content {
                case .photo(.saved, _): add([me: "❤️", other: "❤️", friend: "😮"])
                case .text(let text) where text.hasPrefix("Who"): add([me: "👍", other: "👍", friend: "🔥"])
                case .text(let text) where text.hasPrefix("Me!"): add([friend: "🔥", other: "🔥"])
                default: continue
                }
                state.markSeen(item.id, at: Date())
            }
        }
    }

    /// What you sent, at every stage, and replies to a text and to a photo.
    @MainActor private func addReceipts(_ vault: Vault, me: UUID, peers: [UUID], now: Int64) async throws {
        let roster = try await vault.inspect { state, _ in state.groups.values.first?.roster }
        let friend = peers[0]
        // Your own copy of something in a group is addressed to you.
        try await addPhoto(vault, from: me, to: roster == nil ? friend : me, time: now - 420_000, outgoing: true, group: roster)
        if roster != nil {
            try await addPhoto(vault, from: me, to: me, time: now - 400_000, outgoing: true, seconds: 5,
                               retention: .replay, group: roster)
        }
        try await vault.transaction { state in
            let thread = roster.map { ConversationID.group($0.id) } ?? .direct(friend)
            let others = roster?.members.map(\.id).filter { $0 != me } ?? [friend]
            func find(_ matches: (ChatItem) -> Bool) -> ItemReference? {
                state.history.values.first { $0.conversation == thread && matches($0) }?.reference
            }
            let question = find { if case .text(let text) = $0.content { text.hasPrefix("Who") } else { false } }
            let picture = find { $0.outgoing && $0.content == .photo(retention: .saved, seconds: nil) }
            let texts: [(String, Int64, Bool, ItemReference?)] = [
                ("Count me in", 300, true, question), ("Love this one! Is that the north shore?", 240, false, picture),
                ("It is. We should leave early on Friday so that we’re there before dark", 180, true, nil),
                ("OK", 50, true, nil), ("Bring a jacket", 10, true, nil)
            ]
            for (text, seconds, outgoing, reply) in texts {
                let id = UUID(), time = now - seconds * 1000
                if let roster, let author = roster.member(outgoing ? me : friend), let owner = roster.member(me) {
                    let context = GroupMessageContext(groupID: roster.id, revision: roster.revision, messageID: UUID(),
                                                      sender: author, owner: owner)
                    state.recordGroup(.text(text), context: context, id: id, issuedAt: time, policy: .initial)
                    state.history[id]?.reply = reply
                } else {
                    state.record(.text(text), id: id, peer: friend, issuedAt: time, outgoing: outgoing,
                                 policy: .initial, message: UUID(), reply: reply)
                }
                if !outgoing { state.markSeen(id, at: Date()) }
            }
            for item in state.history.values where item.conversation == thread && item.outgoing {
                let last = item.content == .text("Bring a jacket"), arrived = item.content == .text("OK")
                state.history[item.id]?.status = last ? .queued : .sent
                if roster != nil {
                    state.history[item.id]?.progress = GroupProgress(recipients: Dictionary(
                        uniqueKeysWithValues: others.map { ($0, last ? .queued : .sent) }))
                }
                guard !last else { continue }
                state.history[item.id]?.marks = Dictionary(uniqueKeysWithValues: others.enumerated().map { index, person in
                    (person, ItemTimes(delivered: item.issuedAt + 2_000,
                                       seen: arrived || index > 0 ? nil : item.issuedAt + 60_000))
                })
                if case .photo = item.content { state.history[item.id]?.openedBy = [friend] }
                if item.reference == picture {
                    state.history[item.id]?.reactions = [friend: Reaction(emoji: "😍", revision: 1)]
                }
            }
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

    /// Saved in the chat and watched, so that it shows its first frame.
    @MainActor private func addVideo(_ vault: Vault, from sender: UUID, time: Int64) async throws {
        let files = try vault.videoFiles, clip = try await Self.movie(files, quality: .hd30, audio: false)
        defer { clip.discard() }
        let video = try VideoParts.seal(file: clip.url, in: files.staging, id: UUID())
        try await vault.transaction(publishingVideo: video) { state in
            guard let author = state.contacts[sender]?.card, let me = state.account?.card else { throw Viewer.Failure.unavailable }
            let descriptor = VideoDescriptor(manifest: video.manifest, key: video.key, sender: author, recipient: me, context: nil,
                                             messageID: UUID(), deliveryID: UUID(), issuedAt: time, expiresAt: time + 86_400_000,
                                             quality: clip.quality, hasAudio: clip.hasAudio, durationMS: clip.durationMS,
                                             retention: .saved, playback: .loop, policy: .initial)
            state.acceptVideo(descriptor, message: .message(sender: sender, id: descriptor.messageID), id: video.assetID,
                              deadline: descriptor.expiresAt)
            state.markSeen(video.assetID, at: Date())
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
                      angle: CGFloat = 90) async throws -> VideoDraft {
        let writer = try VideoRecorder(files: files, quality: quality, audio: audio, angle: angle, front: false)
        let camera = try await GeneratedCamera(quality)
        for index in 0..<quality.fps / 5 {
            try await camera.wait { writer.videoReady && writer.audioReady }
            try writer.appendVideo(camera.frame(index))
            if audio { try writer.appendAudio(sound(at: camera.time(index), count: 48_000 / quality.fps)) }
        }
        return try await writer.finish()
    }

    /// What Camera does with a real lens. `untilLimit` passes a minute, counts down and stops.
    /// `losingSound` goes on until the recorder notices that sound has stopped.
    static func record(_ files: VideoFiles, plan: RecordingPlan, audio: Bool, untilLimit: Bool,
                       losingSound: Bool = false, footage: Footage = .init(),
                       status: @escaping @MainActor @Sendable (RecordingStatus) -> Void) async throws -> VideoDraft {
        let limits = untilLimit ? RecordingLimits(seconds: 63) : RecordingLimits()
        let recorder = try AutomaticRecorder(files: files, plan: plan, audio: audio, angle: footage.angle, front: false,
                                             limits: limits) { value in Task { @MainActor in status(value) } }
        let camera = try await GeneratedCamera(plan.source, plain: untilLimit, footage: footage)
        for index in 0..<(untilLimit || losingSound ? .max : 6) {
            try await camera.wait { recorder.videoReady && recorder.audioReady }
            let full = try recorder.appendVideo(camera.frame(index))
            if audio, !losingSound || index < 6 {
                try recorder.appendAudio(sound(at: camera.time(index), count: 48_000 / plan.source.fps))
            }
            if full { break }
        }
        return try await recorder.finish()
    }

    /// One immutable pixel buffer is enough for a static scene. Each frame is still a real sample.
    private struct GeneratedCamera {
        let quality: VideoQuality
        let image: CVPixelBuffer
        let format: CMVideoFormatDescription

        init(_ quality: VideoQuality, plain: Bool = false, footage: Footage = .init()) async throws {
            self.quality = quality
            let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
            var buffer: CVPixelBuffer?
            let pixelFormat = plain ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
            guard CVPixelBufferCreate(nil, quality.width, quality.height, pixelFormat,
                                      options, &buffer) == kCVReturnSuccess, let buffer else {
                throw VideoCaptureError.invalid
            }
            image = buffer
            if plain {
                // A flat slate in the camera's native format keeps a long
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
                    let size = footage.landscape ? CGSize(width: 960, height: 540) : CGSize(width: 540, height: 960)
                    let scene = ZStack { if footage.light { Color.white } else { Horizon() } }
                    guard let image = ImageRenderer(content: scene.frame(width: size.width, height: size.height)).cgImage
                    else { throw VideoCaptureError.invalid }
                    return image
                }
                let picture = CIImage(cgImage: source).oriented(footage.landscape ? .up : .left)
                let scale = CGFloat(quality.width) / picture.extent.width
                CIContext().render(picture.transformed(by: CGAffineTransform(scaleX: scale, y: scale)), to: buffer)
            }
            var format: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                               formatDescriptionOut: &format) == noErr, let format
            else { throw VideoCaptureError.invalid }
            self.format = format
        }

        func time(_ index: Int) -> CMTime { CMTime(value: Int64(index), timescale: Int32(quality.fps)) }

        func frame(_ index: Int) throws -> CMSampleBuffer {
            let timing = CMSampleTimingInfo(duration: quality.frameInterval, presentationTimeStamp: time(index),
                                            decodeTimeStamp: .invalid)
            return try CMSampleBuffer(imageBuffer: image, formatDescription: format, sampleTiming: timing)
        }

        func wait(until ready: () -> Bool) async throws {
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + .seconds(5)
            while !ready() {
                guard ContinuousClock.now < deadline else { throw VideoCaptureError.interrupted }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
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
