#if DEBUG
import SwiftUI
import SignalKit

enum SyntheticScenario: String {
    case welcome, denied, capture, received, blocked, chats, mixed, replays, history
    case groupCreator, groupMember, groupOffline, groupNames

    case groupLake, groupChanging, groupMedia, groupFail, groupLong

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

    @MainActor func session() async throws -> Session {
        let vault = try Vault(namespace: UUID())
        let groups = SyntheticGroups(scenario: self)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { request in
            switch request.url?.lastPathComponent {
            case "send": (204, Data())
            case "list": (200, Data(#"{"entries":[]}"#.utf8))
            case "count": (200, Data(#"{"count":20}"#.utf8))
            default: try await groups.handle(request, offline: self == .groupOffline)
            }
        }
        if self != .welcome {
            let me = UUID()
            let names = withGroup ?
                ["Maya Chen", "River", "Zoe Kim", "Alex Morgan", "Leo Park"] +
                    (self == .groupMember || duplicateNames ? ["River"] : []) :
                self == .chats ?
                ["River", "Maya Chen", "Alex Morgan", "Nia Brooks", "Oliver Reed", "Zoe Kim", "Iris Patel", "Leo Park"] :
                ["River"]
            let peers = names.indices.map { index in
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
                    let recent: [(index: Int, minutes: Int, outgoing: Bool)] =
                        [(1, 2, false), (1, 3, false), (3, 37, true), (4, 68, false), (5, 137, true), (6, 334, false)]
                    for (index, minutes, outgoing) in recent {
                        let id = UUID()
                        state.record(.text("Private test message"), id: id, peer: peers[index],
                                     issuedAt: now - Int64(minutes) * 60_000, outgoing: outgoing, policy: .initial)
                        if outgoing { state.history[id]?.status = .sent }
                        else if index != 1 { state.markSeen(id, at: Date()) }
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
            if self == .received || self == .blocked || self == .chats {
                try await addPhoto(vault, from: peers[0], to: me, time: now - 420_000, outgoing: false)
            }
            if self == .chats {
                try await addPhoto(vault, from: me, to: peers[2], time: now - 960_000, outgoing: true)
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
        return Session(vault: vault, relay: relay, camera: camera)
    }

    @MainActor private func addPhoto(_ vault: Vault, from sender: UUID, to recipient: UUID,
                                     time: Int64, outgoing: Bool, seconds: Int? = nil,
                                     retention: Retention = .saved, group: GroupAudience? = nil) async throws {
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
}
#endif
