import SignalKit
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class StateRowsTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ClipRelay()

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    /// What two friends have stored after each step of a real exchange: a text, a view-once photo, a saved video,
    /// a reaction, a group and a story. The last text still waits to be sent.
    private func exchange() async throws -> (author: [LocalState], friend: [LocalState]) {
        let all = try await mail.clips.groups.phones(namespaces)
        let phones = try [all.0, all.1, all.2].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
        let (a, b, c) = (phones[0], phones[1], phones[2])
        var author: [LocalState] = [], friend: [LocalState] = []
        func step(_ work: () async throws -> Void) async throws {
            try await work()
            author.append(try await a.state())
            friend.append(try await b.state())
            for phone in phones + phones { for _ in 0..<8 where try await phone.exchange.sync(now: Date()) {} }
            author.append(try await a.state())
            friend.append(try await b.state())
        }

        try await step { _ = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial) }
        try await step { _ = try await b.exchange.sendText("Hello yourself", to: a.id, expectedPolicy: .initial) }
        try await step {
            let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
                .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
            _ = try await a.exchange.send(photo, to: b.id, seconds: nil, retention: .replay, expectedPolicy: .initial)
        }
        try await step {
            let clip = try VideoParts.seal(Data(repeating: 7, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
            _ = try await a.exchange.sendVideo(clip, draft: VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true),
                                               to: .direct(b.id), playback: .loop, retention: .saved,
                                               expectedPolicy: .initial, audience: nil)
        }
        try await step {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            try await b.vault.transaction { state in
                let text = try XCTUnwrap(state.history.values.first { $0.content == .text("Hello") })
                try state.react("👍", to: text.id, now: now)
            }
        }
        try await step {
            let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
            for phone in [b, c] { try await phone.service.refresh() }
            try await b.verify(c, in: id)
            try await c.verify(b, in: id)
        }
        try await step {
            let groups = try await a.state().groups
            let roster = try XCTUnwrap(groups.values.first).roster
            _ = try await a.exchange.sendGroup(.text("Hello all"), expected: roster)
        }
        try await step {
            let story = try VideoParts.seal(Data(repeating: 9, count: 5_000), in: a.vault.videoFiles.staging, id: UUID())
            _ = try await a.exchange.postStory(story, content: StoryContent(media: .photo, preview: Data([1, 2, 3])))
        }
        _ = try await a.exchange.sendText("Still here", to: b.id, expectedPolicy: .initial)
        author.append(try await a.state())

        let last = try XCTUnwrap(friend.last)
        XCTAssertEqual(last.history.count, 5, "Two texts, a photo, a video and a text in the group")
        XCTAssertEqual(last.inbox.count, 1)
        XCTAssertEqual([last.videos.count, last.stories.count, last.groups.count], [1, 1, 1])
        XCTAssertTrue(try XCTUnwrap(author.last).history.values.contains { $0.reactions?.isEmpty == false })
        return (author, friend)
    }

    func testEveryFieldOfTheStateHasItsPlace() {
        let stored = Mirror(reflecting: LocalState()).children.compactMap(\.label)
        XCTAssertGreaterThan(stored.count, 40)
        XCTAssertEqual(LocalState.places.map(\.name).sorted(), stored.sorted(), "A field without a row is lost")
        XCTAssertEqual(StateRows.tables.sorted(), (LocalState.places.filter(\.isTable).map(\.name) + ["fields"]).sorted())
        XCTAssertTrue(Set(StateRows.tables).isSuperset(of: ["history", "contacts", "receipts", "attachmentIDs", "fields"]))
        XCTAssertFalse(StateRows.tables.contains("records"))
    }

    private func assertComesBack(_ state: LocalState, _ name: String, line: UInt = #line) throws {
        let rows = try StateRows.rows(of: state)
        XCTAssertTrue(Set(rows.keys).isSubset(of: StateRows.tables), name, line: line)
        // Not XCTAssertEqual, which would print two whole states.
        let back = try StateRows.state(from: rows)
        XCTAssertTrue(back == state, name, line: line)
    }

    func testAStateComesBackFromItsRows() async throws {
        try assertComesBack(LocalState(), "empty")
        let (author, friend) = try await exchange()
        for (name, states) in [("author", author), ("friend", friend)] {
            for (index, state) in states.enumerated() { try assertComesBack(state, "\(name) \(index)") }
        }
        var filled = Set<String>()
        for state in [try XCTUnwrap(author.last), try withTheRest(XCTUnwrap(friend.last))] {
            try assertComesBack(state, "filled")
            let rows = try StateRows.rows(of: state)
            filled.formUnion(rows.filter { !$0.value.isEmpty }.keys)
            filled.formUnion(rows["fields", default: [:]].keys)
        }
        XCTAssertEqual(LocalState.places.map(\.name).filter { !filled.contains($0) }, [], "Not tested")
    }

    /// What the exchange above doesn't lead to.
    private func withTheRest(_ friend: LocalState) throws -> LocalState {
        var state = friend
        let me = try XCTUnwrap(state.account).card, other = Card(id: UUID(), identityKey: Data([1, 2, 3])), now: Int64 = 1_000_000
        let digest = Data(repeating: 5, count: 32), packet = Packet(kind: 3, bytes: Data([4, 5, 6]))
        let reference = ItemReference(author: me.id, message: UUID()), thread = ConversationID.direct(other.id)
        let request = PendingFriendRequest(id: UUID(), inviteID: UUID(), issuer: me, requester: other, peerGeneration: UUID(),
                                           challengeDigest: digest, issuedAt: now, expiresAt: now + 1, name: "Avery")
        state.cameraRollExplained = true
        state.videoQuality = .hd60
        state.friendNames = [other.id: "Avery"]
        state.username = Username(name: "Robin", at: now)
        state.usernames = [other.id: Username(name: "Avery", at: now)]
        state.friendInvites = [other.id: FriendInvite(id: UUID(), issuer: me, challengeDigest: digest, issuedAt: now,
                                                      expiresAt: now + 1, label: "Avery")]
        state.friendScanCursor = UUID()
        state.pendingFriendRequests = [request.id: request]
        state.defaultReaction = "❤️"
        state.friendRequestName = "Robin"
        state.friendWaits = [request.id: FriendWait(binding: FriendBinding(request), peerGeneration: UUID(), acceptanceID: nil,
                                                    expiresAt: now)]
        state.friendOutbox = [request.id: FriendDelivery(owner: me, peer: other, peerGeneration: UUID(), requestID: request.id,
                                                         deliveryID: UUID(), expiresAt: now, packet: packet,
                                                         isAcknowledgement: true)]
        state.pendingOpens = [UUID(): PendingOpen(deliveryID: UUID(), expiresAt: now)]
        state.heldEvents = ["held": HeldEvent(event: ChatEvent(
            deliveryID: UUID(), issuedAt: now, expiresAt: now + 1, sender: other.id, recipient: me.id, groupID: nil,
            kind: .saved(notice: UUID(), reference, .photo)), generation: UUID())]
        state.heldMarks = [HeldMark(peer: other.id, generation: UUID(), thread: thread,
                                    mark: ItemMark(item: reference, stage: .seen, at: now), until: now + 1)]
        state.sentRecords = [reference.message: SentMedia(thread: thread, kind: .video, timer: 60_000, period: nil, revision: 2,
                                                          holders: [other.id: .init(generation: UUID())])]
        state.removedFriends = [other.id]
        state.silenced = [other.id: [UUID(), UUID()]]
        state.mutedStrangers = [other.id: now]
        state.typedText = [thread.rowKey(): "Half a thought"]
        state.relayAddress = URL(string: "https://relay.example")
        state.keptShot = KeptShot(
            assetID: UUID(), key: digest,
            media: .video(.init(quality: .hd60, durationMS: 4_000, hasAudio: true, picture: CGSize(width: 1080, height: 1920),
                                playback: .once, muted: true, soundLost: false)),
            storedAt: now, caption: SnapCaption(text: "On the way", y: 0.25), drawing: Data([1, 2]), ink: Data([3]),
            options: ShotOptions(seconds: nil, recipient: thread, story: false, approvedTimer: .initial), replyTo: thread,
            postsStory: true, audience: GroupAudience(id: UUID(), revision: 2, members: [], policy: .initial))
        state.storySettings = StorySettings(excluded: [other.id], hidesViews: true)
        state.videoCancellations = [UUID(): VideoCancellation(sender: me, deadline: now)]
        return state
    }

    /// Both are in stored states, and they are not equal.
    func testNilAndEmptyAreKeptApart() throws {
        var state = LocalState()
        state.friendNames = [:]
        state.removedFriends = []
        state.heldMarks = []
        state.friendOutbox = [:]
        let rows = try StateRows.rows(of: state)
        try assertComesBack(state, "empty collections")
        XCTAssertFalse(state == LocalState())
        // The first entry takes the place of the empty collection, and the other way round.
        let friend = UUID()
        var named = state
        named.friendNames = [friend: "Avery"]
        for (old, new) in [(state, named), (named, state), (state, LocalState()), (LocalState(), named), (named, LocalState())] {
            var changed = try StateRows.rows(of: old)
            apply(try StateRows.diff(from: old, to: new), to: &changed)
            XCTAssertTrue(try StateRows.state(from: changed) == new)
        }
        XCTAssertEqual(rows.keys.sorted(), ["fields"])
    }

    func testOnlyWhatChangedIsInTheDiff() async throws {
        let states = try await exchange().author, before = try XCTUnwrap(states.last)
        var after = before
        let item = try XCTUnwrap(before.history.keys.first), friend = try XCTUnwrap(before.contacts.keys.first)
        after.history[item]?.seenAt = Date(timeIntervalSince1970: 1)
        after.contacts[friend] = nil
        let diff = try StateRows.diff(from: before, to: after)
        XCTAssertEqual(diff.put.mapValues { Array($0.keys) }, ["history": [item.uuidString]])
        XCTAssertEqual(diff.removed, ["contacts": [friend.uuidString]])
        XCTAssertFalse(diff.isEmpty)
    }

    func testEqualStatesGiveAnEmptyDiff() async throws {
        XCTAssertTrue(try StateRows.diff(from: LocalState(), to: LocalState()).isEmpty)
        let states = try await exchange().friend, state = try XCTUnwrap(states.last)
        // Decoded apart, so that they share nothing.
        let copy = try PropertyListDecoder().decode(LocalState.self, from: PropertyListEncoder().encode(state))
        XCTAssertTrue(try StateRows.diff(from: state, to: copy).isEmpty)
    }

    private func apply(_ diff: StateRows.Diff, to rows: inout StateRows.Rows) {
        for (table, put) in diff.put { rows[table, default: [:]].merge(put) { $1 } }
        for (table, keys) in diff.removed { for key in keys { rows[table]?[key] = nil } }
    }

    func testAStateWrittenAsDiffsEqualsTheStateWrittenWhole() async throws {
        let (author, friend) = try await exchange()
        for states in [author, friend] {
            XCTAssertGreaterThan(states.count, 10)
            var rows = try StateRows.rows(of: states[0])
            for (old, new) in zip(states, states.dropFirst()) { apply(try StateRows.diff(from: old, to: new), to: &rows) }
            let last = states[states.count - 1], whole = try StateRows.rows(of: last)
            // A set inside an entry is written in any order, so the entries are compared once they are read.
            XCTAssertEqual(rows.compactMapValues { $0.isEmpty ? nil : Set($0.keys) }, whole.mapValues { Set($0.keys) })
            XCTAssertTrue(try StateRows.state(from: rows) == last)
        }
    }

    func testAReceiptIsStoredUnderTheSameKeyEveryTime() throws {
        let id = try XCTUnwrap(UUID(uuidString: "AB12001A-0000-4000-8000-000000000001"))
        let member = GroupMember(card: Card(id: id, identityKey: Data([1])), period: id, startRevision: 3)
        let receipts: [Receipt: String] = [
            .delivery(sender: id, id: id): #"{"delivery":{"id":"\#(id)","sender":"\#(id)"}}"#,
            .friendLink(issuer: id, digest: Data([255, 239])): #"{"friendLink":{"digest":"/+8=","issuer":"\#(id)"}}"#,
            .group(id: id, sender: GroupParticipant(member), message: id):
                #"{"group":{"id":"\#(id)","message":"\#(id)","sender":{"id":"\#(id.relayID)","period":"\#(id.relayID)","startRevision":3}}}"#
        ]
        for (receipt, text) in receipts {
            XCTAssertEqual(try receipt.rowKey(), text)
            XCTAssertEqual(try Receipt(rowKey: text), receipt)
        }
    }

    func testAMessageRowKnowsItsChatItsPlaceAndItsEnd() {
        let peer = UUID(), group = UUID(), me = UUID()
        func item(_ context: GroupMessageContext? = nil, expiry: Date? = nil) -> ChatItem {
            var item = ChatItem(id: UUID(), peer: context?.groupID ?? peer, issuedAt: 1_234, content: .text("Hi"), policy: nil,
                                temporaryExpiry: expiry)
            item.group = context
            return item
        }
        let member = GroupMember(card: Card(id: me, identityKey: Data()), period: UUID())
        let context = GroupMessageContext(groupID: group, revision: 1, messageID: UUID(), sender: member, owner: member)
        let kept = StateRows.index(of: item()), ending = StateRows.index(of: item(context, expiry: Date(timeIntervalSince1970: 2.5)))
        XCTAssertEqual(kept.chat, "direct.\(peer)")
        XCTAssertEqual(kept.position, 1_234)
        XCTAssertNil(kept.ends)
        XCTAssertEqual(ending.chat, "group.\(group)")
        XCTAssertEqual(ending.ends, 2_500)
        XCTAssertEqual(try ConversationID(rowKey: kept.chat), .direct(peer))
        XCTAssertEqual(try ConversationID(rowKey: ending.chat), .group(group))
        for broken in ["", "direct", "direct.", "group.\(peer).\(peer)", "story.\(peer)", "\(peer)"] {
            XCTAssertThrowsError(try ConversationID(rowKey: broken), broken)
        }
        XCTAssertEqual(StateRows.index(of: item(expiry: Date(timeIntervalSince1970: 1e300))).ends, .max)
    }
}
