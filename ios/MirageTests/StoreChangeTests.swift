import SignalKit
import XCTest
@testable import Mirage

@MainActor
final class StoreChangeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private var location: StoreLocation { .namespace(namespaces[0]) }
    private let friend = UUID(), other = UUID()

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
        }
    }

    /// What the vault says about `work`, and nothing later.
    private func changes(in vault: Vault, during work: () async throws -> Void) async throws -> [StoreChange] {
        let stream = vault.changes()
        try await work()
        return try await changes(until: vault, from: stream)
    }

    private func changes(until vault: Vault, from stream: AsyncStream<StoreChange>) async throws -> [StoreChange] {
        // One that stands out, so that everything about the work comes before it.
        let last = ConversationID.direct(UUID())
        try await vault.transaction { $0.receive("The last one", from: last) }
        var all: [StoreChange] = []
        for await change in stream {
            if change.chats.contains(last) { return all }
            all.append(change)
        }
        XCTFail("The changes ended")
        return all
    }

    private func change(from old: LocalState = LocalState(), _ body: (inout LocalState) throws -> Void) rethrows -> StoreChange {
        var state = old
        try body(&state)
        return StoreChange(from: old, to: state)
    }

    // MARK: What a commit changed

    func testATextThatArrivesIsAboutItsChatAndTheCount() async throws {
        let vault = try Vault(location: location, moving: nil), friend = friend
        let changes = try await changes(in: vault) {
            try await vault.transaction { $0.receive("Hello", from: .direct(friend)) }
        }
        XCTAssertEqual(changes, [StoreChange(chats: [.direct(friend)], unread: true)])
    }

    /// The receipt, the sender's session and all else that is stored with it are nobody's business.
    func testATextFromAnotherPhoneIsAboutNothingElse() async throws {
        let phones = try await GroupMailbox().phones(namespaces), (a, b) = (phones.0, phones.1)
        func settle() async throws { for phone in [a, b, a, b, a, b] { try await phone.sync() } }
        // The first ones open the sessions, and each phone learns what the other's Mirage can do.
        for (sender, receiver) in [(a, b), (b, a)] {
            _ = try await sender.exchange.sendText("Before", to: receiver.id, expectedPolicy: .initial)
            try await settle()
        }
        _ = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        let changes = try await changes(in: b.vault) { try await b.sync() }
        XCTAssertEqual(changes, [StoreChange(chats: [.direct(a.id)], unread: true)])
    }

    func testANicknameIsAboutPeopleOnly() async throws {
        let vault = try Vault(location: location, moving: nil), friend = friend
        let changes = try await changes(in: vault) {
            try await vault.transaction { $0.friendNames = [friend: "Avery"] }
        }
        XCTAssertEqual(changes, [StoreChange(people: true)])
    }

    func testAStoryIsAboutStoriesOnly() async throws {
        let vault = try Vault(location: location, moving: nil), author = friend
        let changes = try await changes(in: vault) {
            try await vault.transaction { state in
                let story = Story(asset: UUID(), author: author, message: UUID(), issuedAt: 1_000, expiresAt: 2_000,
                                  manifest: VideoManifest(parts: []), key: Data(), content: StoryContent(media: .photo, preview: Data([1])))
                state.stories[story.asset] = story
            }
            try await vault.transaction { $0.storySettings.hidesInChats = true }
        }
        XCTAssertEqual(changes, [StoreChange(stories: true), StoreChange(stories: true)])
    }

    func testATransactionThatChangesNothingSaysNothing() async throws {
        let vault = try Vault(location: location, moving: nil), friend = friend
        try await vault.transaction { $0.receive("Hello", from: .direct(friend)) }
        let changes = try await changes(in: vault) {
            try await vault.transaction { _ in }
            try await vault.transaction { $0.history = $0.history.filter { _ in true } }
            do {
                try await vault.transaction { state in
                    state.receive("Never", from: .direct(friend))
                    throw CancellationError()
                }
            } catch is CancellationError {}
            // Stored, but no screen shows it.
            try await vault.transaction { $0.receipts[.delivery(sender: friend, id: UUID())] = 1 }
        }
        XCTAssertEqual(changes, [])
    }

    func testEveryChatOfACommitIsNamed() async throws {
        let friend = ConversationID.direct(friend), other = ConversationID.direct(other), third = ConversationID.direct(UUID())
        var old = LocalState()
        for (index, thread) in [friend, other, third].enumerated() { old.receive("\(index)", from: thread) }
        let gone = try XCTUnwrap(old.history.values.first { $0.conversation == friend }).id
        let read = try XCTUnwrap(old.history.values.first { $0.conversation == other }).id
        let change = change(from: old) { state in
            state.history[gone] = nil
            state.history[read]?.seenAt = Date(timeIntervalSince1970: 2)
        }
        XCTAssertEqual(change, StoreChange(chats: [friend, other], unread: true))
    }

    /// It may say so too often. Never too rarely, as the number is only counted again when it does.
    func testWhateverMovesTheCountSaysSo() throws {
        let friend = friend, me = Card(id: UUID(), identityKey: Data([1])), thread = ConversationID.direct(friend)
        var old = LocalState()
        old.account = Account(card: me, credential: Data(), pending: [])
        old.contacts[friend] = Contact(card: Card(id: friend, identityKey: Data([2])), isFriend: true,
                                       localVerified: true, remoteVerified: true)
        old.receive("Unread", from: thread)
        old.receive("Read", from: thread)
        let unread = try XCTUnwrap(old.history.values.first { $0.content == .text("Unread") }).id
        let read = try XCTUnwrap(old.history.values.first { $0.content == .text("Read") }).id
        old.history[read]?.seenAt = Date(timeIntervalSince1970: 1)

        XCTAssertTrue(change(from: old) { $0.history[unread]?.seenAt = Date(timeIntervalSince1970: 2) }.unread)
        XCTAssertTrue(change(from: old) { $0.history[unread] = nil }.unread)
        // What a suspended friend wrote isn't shown, so it isn't counted either.
        XCTAssertTrue(change(from: old) { $0.contacts[friend]?.changed = true }.unread)
        XCTAssertTrue(change(from: old) { $0.contacts[friend] = nil }.unread)
        XCTAssertTrue(change(from: old) { $0.account = nil }.unread)
        XCTAssertEqual(change(from: old) { $0.history[read] = nil }, StoreChange(chats: [thread]))
        XCTAssertEqual(change(from: old) { $0.record(.text("Mine"), id: UUID(), peer: friend, issuedAt: 3_000, outgoing: true,
                                                     policy: .initial) }, StoreChange(chats: [thread]))
    }

    func testAGroupIsAboutGroupsAndTheCount() async throws {
        let phones = try await GroupMailbox().phones(namespaces), (a, b, c) = (phones.0, phones.1, phones.2)
        let made = try await changes(in: a.vault) {
            _ = try await a.service.create(title: "Club", peers: [b.id, c.id])
        }.reduce(into: StoreChange()) { $0.formUnion($1) }
        XCTAssertTrue(made.groups)
        // Its members see what was written there, or no longer do.
        XCTAssertTrue(made.unread)
        XCTAssertFalse(made.stories)
    }

    /// Whom this phone can write to decides what a group and My Story show, and only the sessions say it.
    func testASessionWithSomeoneNewIsAboutPeople() throws {
        let me = UUID(), theirs = SignalEngine(id: friend, records: .init(), pins: [:]), bundle = try theirs.bootstrap()
        let mine = SignalEngine(id: me, records: .init(), pins: [friend: bundle.identityKey]), key = try mine.bootstrap().identityKey
        var old = LocalState()
        old.contacts[friend] = Contact(card: Card(id: friend, identityKey: bundle.identityKey))
        old.records = try mine.records()
        try mine.establish(bundle)
        let begun = try change(from: old) { $0.records = try mine.records() }
        XCTAssertEqual(begun, StoreChange(people: true))

        // Signal gives up on a session that nobody answers. Once they have, it lasts.
        let them = SignalEngine(id: friend, records: try theirs.records(), pins: [me: key])
        _ = try them.open(try mine.seal(Data([1]), to: friend), from: me)
        old.records = try mine.records()
        _ = try mine.open(try them.seal(Data([2]), to: me), from: friend)
        XCTAssertEqual(try change(from: old) { $0.records = try mine.records() }, StoreChange(people: true))
        old.records = try mine.records()
        _ = try mine.seal(Data([3]), to: friend)
        XCTAssertEqual(try change(from: old) { $0.records = try mine.records() }, StoreChange())
    }

    func testAPacketThatWaitsForAFriendIsNotAboutThem() {
        var old = LocalState()
        old.contacts[friend] = Contact(card: Card(id: friend, identityKey: Data()))
        let queued = change(from: old) {
            $0.contacts[friend]?.outbox = [Outgoing(deliveryID: UUID(), expiresAt: 1, packet: Packet(kind: 2, bytes: Data()),
                                                    attachmentID: nil)]
            $0.contacts[friend]?.overtaken = 1
        }
        XCTAssertEqual(queued, StoreChange())
        XCTAssertEqual(change(from: old) { $0.contacts[friend]?.isFriend = true }, StoreChange(people: true, unread: true))
    }

    /// The composer has it already. It goes with its chat, and nothing is stored for a chat that is gone.
    func testWhatIsTypedChangesNoScreen() async throws {
        let phones = try await GroupMailbox().phones(namespaces), (a, b, c) = (phones.0, phones.1, phones.2)
        let club = try await a.service.create(title: "Club", peers: [b.id, c.id])
        let chats: [ConversationID] = [.group(club), .direct(b.id), .direct(c.id)]
        let noted = try await changes(in: a.vault) {
            for chat in chats { try await a.vault.transaction { $0.keepTyped("Half a thought", in: chat) } }
        }
        XCTAssertEqual(noted.filter { $0 != StoreChange() }, [])
        var stored = try await a.state().typedText
        XCTAssertEqual(stored, Dictionary(uniqueKeysWithValues: chats.map { ($0.rowKey(), "Half a thought") }))

        try await a.service.close(club)
        try await a.vault.transaction { try $0.removeFriend(b.card, now: 2_000) }
        stored = try await a.state().typedText
        XCTAssertEqual(stored, [chats[2].rowKey(): "Half a thought"])
        for chat in chats { try await a.vault.transaction { $0.keepTyped("Late", in: chat) } }
        stored = try await a.state().typedText
        XCTAssertEqual(stored, [chats[2].rowKey(): "Late"])
        try await a.vault.transaction { state in
            state.account = Account(card: try state.enrolled().card, credential: Data([9, 9]), pending: [])
        }
        stored = try await a.state().typedText
        XCTAssertNil(stored)
    }

    /// The inbox has it for notifications, and is read again when the message, the person or the group changes.
    func testWhereSomeoneReactedNeverChangesByItself() async throws {
        let phones = try await GroupMailbox().phones(namespaces), (a, b, c) = (phones.0, phones.1, phones.2)
        let group = try await a.service.create(title: "Club", peers: [b.id, c.id]), mine = UUID()
        var old = try await a.state()
        old.record(.text("Mine"), id: mine, peer: b.id, issuedAt: 1_000, outgoing: true, policy: .initial)
        var new = old
        new.keep(Reaction(emoji: "👍", revision: 1), from: b.id, on: mine)
        XCTAssertEqual(new.reactionChats, [b.id: "direct.\(b.id)"])
        XCTAssertEqual(StoreChange(from: old, to: new), StoreChange(chats: [.direct(b.id)]))

        old = new
        try new.removeFriend(b.card, now: 2_000)
        XCTAssertEqual(new.reactionChats, [:])
        let removed = StoreChange(from: old, to: new)
        XCTAssertTrue(removed.people)
        XCTAssertFalse(removed.rest)

        let known = [b.id: ConversationID.group(group).rowKey()]
        try await a.vault.transaction { $0.reactionChats = known }
        let left = try await changes(in: a.vault) { try await a.service.close(group) }
        let after = try await a.state().reactionChats
        XCTAssertEqual(after, [:])
        XCTAssertEqual(left.last?.groups, true)
        XCTAssertFalse(left.contains(where: \.rest))
    }

    /// A property that a later build adds counts as shown until someone decides, and none is named that isn't there.
    func testEveryStoredPropertyIsDecidedOnce() {
        XCTAssertEqual(StoreChange.subjects.keys.sorted(), LocalState.places.map(\.name).sorted())
        XCTAssertEqual(change { $0.defaultReaction = "👍" }, StoreChange(rest: true))
    }

    func testAUnionKeepsBoth() {
        let friend = ConversationID.direct(friend), other = ConversationID.direct(other)
        var all = StoreChange(chats: [friend], unread: true)
        XCTAssertFalse(all.isEmpty)
        all.formUnion(StoreChange(chats: [other], people: true, stories: true))
        XCTAssertEqual(all, StoreChange(chats: [friend, other], people: true, stories: true, unread: true))
        all.formUnion(StoreChange(groups: true, rest: true))
        XCTAssertEqual(all, StoreChange(chats: [friend, other], people: true, groups: true, stories: true, unread: true, rest: true))
        XCTAssertTrue(StoreChange().isEmpty)
        for one in [StoreChange(people: true), StoreChange(groups: true), StoreChange(stories: true), StoreChange(unread: true),
                    StoreChange(rest: true)] { XCTAssertFalse(one.isEmpty) }
    }

    // MARK: Who hears it

    func testEveryListenerHearsEveryChangeSinceItCame() async throws {
        let vault = try Vault(location: location, moving: nil), friend = friend, other = other
        let first = vault.changes()
        try await vault.transaction { $0.receive("One", from: .direct(friend)) }
        let second = vault.changes()
        // Someone who has gone is in nobody's way.
        _ = vault.changes()
        try await vault.transaction { $0.receive("Two", from: .direct(other)) }
        let one = StoreChange(chats: [.direct(friend)], unread: true), two = StoreChange(chats: [.direct(other)], unread: true)
        var early: [StoreChange] = [], late: [StoreChange] = []
        for await change in first.prefix(2) { early.append(change) }
        for await change in second.prefix(1) { late.append(change) }
        XCTAssertEqual(early, [one, two])
        XCTAssertEqual(late, [two])
    }

    func testWhatASecondVaultWroteIsToldAfterReadingItOnce() async throws {
        let app = try Vault(location: location, moving: nil), extensions = try Vault(location: location, recovers: false), friend = friend
        let changes = try await changes(in: app) {
            try await extensions.transaction { $0.receive("Hello", from: .direct(friend)) }
            try await app.readElsewhere()
            try await app.readElsewhere()
        }
        XCTAssertEqual(changes, [StoreChange(chats: [.direct(friend)], unread: true)])
    }

    /// Whatever the vault does next can be the first to read another process's commit.
    func testAnotherProcessIsHeardHoweverItsCommitIsRead() async throws {
        let vault = try Vault(location: location, moving: nil), stored = try StoredVault(namespaces[0]), friend = friend
        let stream = vault.changes()
        func write(_ name: String) async throws {
            let state = try await vault.inspect { state, _ in state }
            var next = state
            next.friendNames = [friend: name]
            // It tells nobody.
            try stored.store(next, over: state)
        }
        try await write("Read")
        _ = try await vault.inspect { state, _ in state.history.count }
        try await write("Written over")
        try await vault.transaction { $0.defaultReaction = "👍" }
        let changes = try await changes(until: vault, from: stream)
        XCTAssertEqual(changes, [StoreChange(people: true), StoreChange(people: true), StoreChange(rest: true)])
    }

    /// A transaction that fails has still read what another process wrote.
    func testAFailedTransactionTellsOnlyWhatAnotherProcessWrote() async throws {
        let vault = try Vault(location: location, moving: nil), extensions = try Vault(location: location, recovers: false), friend = friend
        let changes = try await changes(in: vault) {
            try await extensions.transaction { $0.friendNames = [friend: "Avery"] }
            do {
                try await vault.transaction { state in
                    state.receive("Never", from: .direct(friend))
                    throw CancellationError()
                }
            } catch is CancellationError {}
        }
        XCTAssertEqual(changes, [StoreChange(people: true)])
    }

    func testTheChangesEndWithTheVault() async throws {
        var vault: Vault? = try Vault(location: location, moving: nil)
        let stream = try XCTUnwrap(vault).changes()
        vault = nil
        for await change in stream { XCTFail("\(change)") }
    }
}

private extension LocalState {
    mutating func receive(_ text: String, from thread: ConversationID) {
        guard case .direct(let peer) = thread else { return XCTFail("Only someone writes") }
        record(.text(text), id: UUID(), peer: peer, issuedAt: 1_000, outgoing: false, policy: .initial)
    }
}
