import Security
import SignalKit
import SwiftUI
import XCTest
@testable import Mirage

@MainActor
final class HistoryTests: XCTestCase {
    private let namespace = UUID()
    private let me = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let peer = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let sent = Date(timeIntervalSince1970: 1_000)
    private var short: ChatPolicy { ChatPolicy(duration: .fiveMinutes, revision: 1, author: me) }

    override func tearDown() async throws {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Mirage.Store",
                       kSecAttrAccount: namespace.uuidString] as CFDictionary)
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    private func device(talkingTo other: UUID) -> LocalState {
        var state = LocalState()
        state.contacts[other] = Contact(card: Card(id: other, identityKey: Data()),
                                        isFriend: true, localVerified: true, remoteVerified: true)
        return state
    }

    func testChoicesAndFirstRead() throws {
        XCTAssertEqual(ChatDuration.allCases.map(\.rawValue), [300, 3600, 86400, 604800, 1209600, 2592000, 0])
        for invalid in ["-300", "1", "301"] {
            XCTAssertThrowsError(try JSONDecoder().decode(ChatDuration.self, from: Data(invalid.utf8)))
        }
        let firstRead = sent + 600
        for duration in ChatDuration.allCases {
            let id = UUID()
            var sender = device(talkingTo: peer)
            var receiver = device(talkingTo: me)
            XCTAssertEqual(sender.policy(for: peer).duration.rawValue, 86400)
            let policy = ChatPolicy(duration: duration, revision: 1, author: me)
            sender.record(.text("Hello"), id: id, peer: peer, issuedAt: 1_000_000, outgoing: true, policy: policy)
            receiver.record(.text("Hello"), id: id, peer: me, issuedAt: 1_000_000, outgoing: false, policy: policy)
            XCTAssertNil(receiver.sweepPhotos(at: firstRead))
            XCTAssertEqual(receiver.history[id]?.isUnread, true)
            receiver.markSeen(id, at: firstRead)
            receiver.markSeen(id, at: firstRead + 60)
            XCTAssertEqual(receiver.history[id]?.isUnread, false)
            XCTAssertEqual(receiver.history[id]?.seenAt, firstRead)
            let interval = TimeInterval(duration.rawValue)
            XCTAssertEqual(sender.history[id]?.deadline, duration == .never ? nil : sent + interval)
            XCTAssertEqual(receiver.history[id]?.deadline, duration == .never ? nil : firstRead + interval)
        }
    }

    func testConcurrentSettingsAndSweep() {
        var left = device(talkingTo: peer)
        var right = device(talkingTo: me)
        let never = ChatPolicy(duration: .never, revision: 1, author: peer)
        let old = UUID(), unread = UUID(), neverExpires = UUID()
        left.record(.text("Old"), id: old, peer: peer, issuedAt: 1_000_000, outgoing: true, policy: short)
        left.merge(never, for: peer)
        right.merge(never, for: me)
        right.merge(short, for: me)
        XCTAssertEqual(left.policy(for: peer), right.policy(for: me))
        XCTAssertEqual(left.policy(for: peer), never)

        left.record(.text("Kept"), id: neverExpires, peer: peer, issuedAt: 1_001_000, outgoing: true, policy: never)
        left.record(.text("Unread"), id: unread, peer: peer, issuedAt: 1_000_000, outgoing: false, policy: short)
        XCTAssertEqual(left.policy(for: peer), never)
        XCTAssertEqual(left.sweepPhotos(at: sent + 299), sent + 300)
        XCTAssertNil(left.sweepPhotos(at: sent + 300))
        XCTAssertEqual(Set(left.history.keys), [unread, neverExpires])
        let newer = ChatPolicy(duration: .oneHour, revision: 2, author: me)
        left.merge(newer, for: peer)
        left.merge(never, for: peer)
        XCTAssertEqual(left.policy(for: peer), newer)
        left.markSeen(unread, at: sent + 400)
        XCTAssertNil(left.sweepPhotos(at: sent + 700))
        XCTAssertEqual(Set(left.history.keys), [neverExpires])
    }

    func testATimerRevisionFarAheadIsIgnored() {
        let furthest: UInt64 = 1 << 32
        for known in [0, 1, furthest + 7] as [UInt64] {
            for (step, accepted) in [(1, true), (furthest, true), (furthest + 1, false), (.max - 2 - known, false)] {
                var state = device(talkingTo: peer)
                state.contacts[peer]?.policy = known == 0 ? .initial : ChatPolicy(duration: .oneHour, revision: known, author: me)
                let before = state.policy(for: peer)
                let sent = ChatPolicy(duration: .never, revision: known + step, author: peer)
                state.record(.setting, id: UUID(), peer: peer, issuedAt: 1_000_000, outgoing: false, policy: sent)
                XCTAssertEqual(state.policy(for: peer), accepted ? sent : before, "\(known) + \(step)")
                XCTAssertEqual(state.history.count, accepted ? 1 : 0, "No notice of a change that wasn't made")

                // The rest of a message still arrives, and that copy keeps the time it came with.
                let text = UUID()
                state.record(.text("Hello"), id: text, peer: peer, issuedAt: 1_000_000, outgoing: false, policy: sent)
                XCTAssertEqual(state.history[text]?.policy, sent)
                XCTAssertEqual(state.policy(for: peer), accepted ? sent : before, "\(known) + \(step)")
                XCTAssertEqual(state.history.count, accepted ? 2 : 1)
            }
        }
    }

    func testRestartAndStatus() async throws {
        let vault = try Vault(namespace: namespace)
        let notice = UUID(), text = UUID(), now = sent, other = peer, policy = short
        let initial = device(talkingTo: peer)
        let packet = Outgoing(deliveryID: notice, expiresAt: 87_400_000,
                              packet: Packet(kind: 2, bytes: Data([1])), attachmentID: nil)
        try await vault.transaction { state in
            state = initial
            state.record(.setting, id: notice, peer: other, issuedAt: 1_000_000, outgoing: true, policy: policy)
            state.contacts[other]?.outbox.append(packet)
            state.statuses[notice] = SendRecord(recipient: other, issuedAt: 1_000_000, status: .queued)
            state.finish(packet, peer: other, status: .sent)
            state.record(.text("Hello"), id: text, peer: other, issuedAt: 1_000_000, outgoing: false, policy: policy)
            state.markSeen(text, at: now + 60)
        }
        let restarted = try Vault(namespace: namespace)
        var state = try await restarted.transaction { $0 }
        XCTAssertEqual(state.history[notice]?.content, .setting)
        XCTAssertEqual(state.history[notice]?.status, .sent)
        XCTAssertEqual(state.statuses[notice]?.status, .sent)
        XCTAssertEqual(state.policy(for: peer), short)
        XCTAssertEqual(state.history[text]?.content, .text("Hello"))
        state.markSeen(text, at: sent + 150)
        XCTAssertEqual(state.history[text]?.deadline, sent + 360)
        XCTAssertNil(state.sweepPhotos(at: sent + 360))
        XCTAssertNil(state.history[text])
    }

    private func snap(_ retention: Retention, policy: ChatPolicy? = nil) throws -> Snap {
        try Snap(senderID: me, recipientID: peer, issuedAt: 1_000_000, digest: Data(repeating: 1, count: 32),
                 key: Data(repeating: 2, count: 32), retention: retention, policy: policy)
    }

    func testAuthenticatedSavedPolicyOnly() throws {
        let saved = try snap(.saved, policy: short)
        let encoded = try JSONEncoder().encode(saved)
        XCTAssertEqual(try JSONDecoder().decode(Snap.self, from: encoded).policy, short)
        XCTAssertNil(try snap(.replay).policy)
        XCTAssertThrowsError(try snap(.replay, policy: short))
        XCTAssertThrowsError(try snap(.saved, policy: ChatPolicy(duration: .never, revision: 1, author: UUID())))
        XCTAssertThrowsError(try snap(.saved, policy: ChatPolicy(duration: .never, revision: 0, author: nil)))
        XCTAssertThrowsError(try snap(.saved, policy: ChatPolicy(duration: .oneHour, revision: 1, author: nil)))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["retention"] = "once"
        XCTAssertThrowsError(try JSONDecoder().decode(Snap.self, from: JSONSerialization.data(withJSONObject: fields)))
        fields["retention"] = "saved"
        fields["policy"] = nil
        XCTAssertThrowsError(try JSONDecoder().decode(Snap.self, from: JSONSerialization.data(withJSONObject: fields)))
    }

    func testSenderMarkerSurvivesUploadWithoutRetainingPhoto() throws {
        var state = device(talkingTo: peer)
        let snap = try snap(.replay)
        let id = snap.attachmentID
        let upload = Outgoing(deliveryID: UUID(), expiresAt: snap.expiresAt,
                              packet: Packet(kind: 2, bytes: Data([1])), attachmentID: id)
        state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: true)
        state.contacts[peer]?.outbox.append(upload)
        XCTAssertTrue(state.inbox.isEmpty)
        XCTAssertEqual(state.history[id]?.status, .queued)
        state.finish(upload, peer: peer, status: .sent)
        XCTAssertTrue(state.attachmentIDs.isEmpty)
        XCTAssertEqual(state.history[id]?.status, .sent)
        XCTAssertEqual(state.sweepPhotos(at: sent + 86_399), sent + 86_400)
        XCTAssertNil(state.sweepPhotos(at: sent + 86_400))
        XCTAssertTrue(state.history.isEmpty)
    }

    func testPhotoReceiptChangesStatusWithoutReorderingActivityOrReadingMessages() throws {
        var photo = ChatItem(id: UUID(), peer: peer, issuedAt: 1_000_000,
                             content: .photo(retention: .saved, seconds: nil), policy: .initial,
                             temporaryExpiry: nil, status: .sent, seenAt: sent + 90)
        let message = ChatItem(id: UUID(), peer: peer, issuedAt: 1_001_000,
                               content: .text("Private"), policy: .initial, temporaryExpiry: nil)
        XCTAssertEqual(ChatActivity([photo])?.label, "Photo sent")
        XCTAssertEqual(ChatActivity([photo])?.compactLabel, "Sent")
        photo.openedBy = [peer]
        let opened = try XCTUnwrap(ChatActivity([photo]))
        XCTAssertEqual(opened.label, "Photo opened")
        XCTAssertEqual(opened.compactLabel, "Opened")
        XCTAssertEqual(opened.sent, sent)
        let latest = try XCTUnwrap(ChatActivity([message, photo]))
        XCTAssertEqual(latest.label, "New message")
        XCTAssertEqual(latest.sent, sent + 1)
        XCTAssertEqual(latest.unread, 1)
    }

    /// The same number on the tab, on the icon and in the rows, whatever this phone may not show any more.
    func testTheUnreadCountIsWhatTheRowsInChatsAddUpTo() async throws {
        let namespaces = (0..<4).map { _ in UUID() }
        addTeardownBlock {
            for id in namespaces {
                DeviceKey(account: id.uuidString).rollbackCreation()
                try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
            }
        }
        let (a, b, c, _) = try await GroupMailbox().phones(namespaces), now = Date()
        func check(_ state: LocalState, at now: Date, _ expected: Int, _ message: String = "", line: UInt = #line) {
            var swept = state
            _ = swept.sweepPhotos(at: now)
            let inbox = Inbox(swept, now: now)
            let rows = inbox.friends.map { inbox.activity[$0.id] } + inbox.groups.map(\.activity)
            XCTAssertEqual(rows.reduce(0) { $0 + ($1?.unread ?? 0) }, expected, "In the rows. \(message)", line: line)
            XCTAssertEqual(inbox.unread, expected, "On the tab. \(message)", line: line)
            // The extension doesn't sweep.
            XCTAssertEqual(state.unreadCount(now: now), expected, "On the icon. \(message)", line: line)
        }
        check(LocalState(), at: now, 0)

        let group = try await a.service.create(title: "Club", peers: [b.id, c.id])
        for phone in [b, c] { try await phone.service.refresh() }
        try await b.verify(c, in: group)
        try await c.verify(b, in: group)
        for phone in [b, c, b, a] { try await phone.sync() }
        let size = CGSize(width: 6, height: 6)
        let photo = try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) {
            $0.fill(CGRect(origin: .zero, size: size))
        })
        for (sender, recipient) in [(b, a), (c, a), (a, b)] {
            _ = try await sender.exchange.sendText("Hello", to: recipient.id, expectedPolicy: .initial)
            _ = try await sender.exchange.send(photo, to: recipient.id, seconds: nil, retention: .replay, expectedPolicy: .initial)
        }
        _ = try await b.exchange.send(photo, to: a.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for sender in [a, b] { _ = try await sender.exchange.sendGroup(.text("Hello all"), expected: sender.state().audience(for: group)) }
        for phone in [a, b, c, a, b] { try await phone.sync() }

        // Three from B, two from C and one in the group.
        let state = try await a.state()
        check(state, at: now, 6)
        let snaps = state.history.values.filter { $0.conversation == .direct(b.id) && $0.isUnopenedSnap }
        XCTAssertEqual(snaps.count, 2)
        var next = state
        for (index, snap) in snaps.enumerated() {
            next.markSeen(snap.id, at: now)
            check(next, at: now, 5 - index, "After opening a snap")
        }
        check(state, at: now + 172_800, 4, "Two snaps have ended, unopened")
        next = state
        next.contacts[b.id]?.changed = true
        check(next, at: now, 2, "Nothing from someone in doubt, not in the group either")
        next = state
        next.contacts[c.id]?.isFriend = false
        check(next, at: now, 4, "What a friend sent isn't shown once they are none")
        next = state
        try next.removeFriend(b.card, now: Int64(now.timeIntervalSince1970 * 1000))
        XCTAssertFalse(next.history.values.contains { $0.conversation == .direct(b.id) })
        check(next, at: now, 3, "What someone removed wrote in the group stays")

        try await check(b.state(), at: now, 3)
        try await b.service.leave(group)
        let left = try await b.state()
        XCTAssertEqual(left.groups[group]?.active, false)
        check(left, at: now, 3, "It can still be read")
        next = left
        next.groups[group] = nil
        check(next, at: now, 2)
    }

    /// The list has one word for whatever they have looked at. Inside the chat a text is "Read".
    func testATextTheyHaveReadSaysOpenedInTheList() throws {
        var item = ChatItem(id: UUID(), peer: peer, issuedAt: 1_000_000, content: .text("Private"), policy: .initial,
                            temporaryExpiry: nil, status: .sent)
        XCTAssertEqual(ChatActivity([item])?.compactLabel, "Sent")
        XCTAssertEqual(ChatActivity([item])?.label, "Message sent")
        item.marks = [peer: ItemTimes(delivered: 1_000_001)]
        XCTAssertEqual(ChatActivity([item])?.compactLabel, "Delivered")
        XCTAssertEqual(ChatActivity([item])?.label, "Message delivered")
        item.marks = [peer: ItemTimes(delivered: 1_000_001, seen: 1_000_002)]
        XCTAssertEqual(ChatActivity([item])?.compactLabel, "Opened")
        XCTAssertEqual(ChatActivity([item])?.label, "Message opened")
    }

    func testActivityAgeUsesElapsedSendTimeEvenAfterReadingAnOlderSnap() throws {
        var item = ChatItem(id: UUID(), peer: peer, issuedAt: 1_000_000,
                            content: .photo(retention: .saved, seconds: nil), policy: .initial,
                            temporaryExpiry: nil)
        XCTAssertEqual(ChatActivity([item])?.compactLabel, "New snap")
        item.seenAt = sent + 2_419_200
        let activity = try XCTUnwrap(ChatActivity([item]))
        XCTAssertEqual(activity.compactLabel, "Received")
        XCTAssertEqual(activity.unread, 0)
        for (seconds, age) in [(-30, "now"), (59, "now"), (120, "2m"), (32_400, "9h"),
                               (86_400, "1d"), (604_799, "6d"), (604_800, "1w"), (2_419_200, "4w")] {
            XCTAssertEqual(activity.age(at: sent + Double(seconds)), age)
        }
    }

    func testGroupActivityCountsOpensAgainstOriginalRecipientsAndPreservesDeliveryIssues() {
        let author = GroupMember(card: Card(id: me, identityKey: Data()), period: UUID())
        let group = GroupMessageContext(groupID: UUID(), revision: 1, messageID: UUID(),
                                        sender: author, owner: author)
        let other = UUID()
        var item = ChatItem(id: UUID(), peer: group.groupID, issuedAt: 1_000_000,
                            content: .video(retention: .replay, playback: .once, durationMS: 2_000),
                            policy: nil, temporaryExpiry: nil, status: .sent, group: group,
                            progress: GroupProgress(recipients: [peer: .sent, other: .sent]))
        XCTAssertEqual(ChatActivity([item])?.label, "Video sent")
        item.openedBy = [peer]
        XCTAssertEqual(ChatActivity([item])?.label, "Video opened by 1 of 2")
        XCTAssertEqual(ChatActivity([item])?.compactLabel, "Opened by 1 of 2")
        item.openedBy = [peer, other]
        XCTAssertEqual(ChatActivity([item])?.label, "Video opened by 2 of 2")
        item.openedBy = [peer]
        item.progress?.recipients[other] = .queued
        item.status = .partial
        XCTAssertEqual(ChatActivity([item])?.label, "Partially sent · Opened by 1 of 2")
        item.progress?.recipients[other] = .failed
        item.status = .failed
        XCTAssertEqual(ChatActivity([item])?.label, "Send failed · Opened by 1 of 2")
    }

    func testASentGroupSnapSaysOpenedAndCountsUntilAllHave() {
        let author = GroupMember(card: Card(id: me, identityKey: Data()), period: UUID())
        let group = GroupMessageContext(groupID: UUID(), revision: 1, messageID: UUID(), sender: author, owner: author)
        let people = [peer] + (1...4).map { _ in UUID() }
        let photo = ChatItem.Content.photo(retention: .replay, seconds: 5)
        let video = ChatItem.Content.video(retention: .saved, playback: .once, durationMS: 2_000)
        func item(_ content: ChatItem.Content, opened: Int, inGroup: Bool = true) -> ChatItem {
            ChatItem(id: UUID(), peer: inGroup ? group.groupID : peer, issuedAt: 1_000_000, content: content, policy: nil,
                     temporaryExpiry: nil, status: .sent, group: inGroup ? group : nil,
                     progress: inGroup ? GroupProgress(recipients: Dictionary(uniqueKeysWithValues: people.map { ($0, .sent) })) : nil,
                     openedBy: Set(people.prefix(opened)))
        }
        for content in [photo, video] {
            XCTAssertNil(item(content, opened: 0).openedTally)
            XCTAssertNil(item(content, opened: 0).openedTitle)
            let some = item(content, opened: 2), all = item(content, opened: 5)
            XCTAssertEqual(some.openedTally, "2/5")
            XCTAssertEqual(some.openedTitle, "Opened")
            XCTAssertEqual(some.openedLabel, "Opened by 2 of 5")
            XCTAssertNil(all.openedTally)
            XCTAssertEqual(all.openedTitle, "Opened")
            XCTAssertEqual(all.openedLabel, "Opened by 5 of 5")
            let direct = item(content, opened: 1, inGroup: false)
            XCTAssertNil(direct.openedTally)
            XCTAssertEqual(direct.openedTitle, "Opened")
        }
        // The long title has the count already.
        for status in [SendStatus.partial, .failed] {
            var some = item(photo, opened: 2)
            some.status = status
            some.progress?.recipients[people[4]] = status == .partial ? .queued : .failed
            XCTAssertEqual(some.openedLabel, "Opened by 2 of 5")
            XCTAssertNil(some.openedTally, "\(status)")
        }
        XCTAssertNil(item(.text("Private"), opened: 2).openedTally)
        XCTAssertNil(item(.text("Private"), opened: 2).openedTitle)
        var received = item(photo, opened: 2)
        received.status = nil
        XCTAssertNil(received.openedTally)
        XCTAssertNil(received.openedTitle)
    }

    func testSentMediaFitsOneRowAndOmitsViewingRules() throws {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in
            throw Relay.Failure.invalidEndpoint
        }
        let session = try Session(vault: Vault(namespace: namespace), relay: relay, camera: Camera())
        func sentMarker(_ content: ChatItem.Content, opened: Bool = false) throws -> Data {
            let item = ChatItem(id: UUID(), peer: peer, issuedAt: 1_000_000, content: content,
                                policy: nil, temporaryExpiry: nil, status: .sent, openedBy: opened ? [peer] : nil)
            let row = MessageRow(item: item).environment(session).environment(ThreadControls())
                .dynamicTypeSize(.large).frame(width: 300)
            let image = try XCTUnwrap(ImageRenderer(content: row).uiImage)
            XCTAssertLessThanOrEqual(image.size.height, 44, "Delivery and timestamp should fit on one line")
            return try XCTUnwrap(image.pngData())
        }

        let photo = try sentMarker(.photo(retention: .replay, seconds: 10))
        XCTAssertEqual(photo, try sentMarker(.photo(retention: .replay, seconds: nil)))
        let video = try sentMarker(.video(retention: .replay, playback: .once, durationMS: 8_000))
        XCTAssertEqual(video, try sentMarker(.video(retention: .replay, playback: .loop, durationMS: 23_000)))
        XCTAssertNotEqual(photo, video)
        XCTAssertNotEqual(photo, try sentMarker(.photo(retention: .replay, seconds: 10), opened: true))
        XCTAssertNotEqual(video, try sentMarker(.video(retention: .replay, playback: .once, durationMS: 8_000),
                                                opened: true))
    }

    func testQueuedSavedCopyLosesKeyBeforeDelivery() async throws {
        let vault = try Vault(namespace: namespace)
        let snap = try snap(.saved, policy: short)
        let id = snap.attachmentID, other = peer, now = sent
        let outgoing = Outgoing(deliveryID: UUID(), expiresAt: snap.expiresAt,
                                packet: Packet(kind: 2, bytes: Data([1])), attachmentID: id)
        let initial = device(talkingTo: peer)
        try await vault.transaction(staging: Data([9]), id: id) { state in
            state = initial
            state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: true)
            state.contacts[other]?.outbox.append(outgoing)
            state.statuses[outgoing.deliveryID] = SendRecord(recipient: other, issuedAt: 1_000_000,
                                                              status: .queued, assetID: id)
        }
        let expired = try await vault.transaction { state in
            _ = state.sweepPhotos(at: now + 300)
            return state
        }
        XCTAssertTrue(expired.inbox.isEmpty)
        XCTAssertNil(expired.history[id])
        XCTAssertNil(expired.statuses[outgoing.deliveryID]?.assetID)
        XCTAssertEqual(expired.contacts[peer]?.outbox.first?.attachmentID, id)
        let file = try await vault.read(id)
        XCTAssertEqual(file, Data([9]))
        try await vault.transaction { $0.finish(outgoing, peer: other, status: .sent) }
        let removed = try? await vault.read(id)
        XCTAssertNil(removed)
    }

    func testPhotoClocksAndSpentMarkers() throws {
        var state = device(talkingTo: me)
        let saved = StoredPhoto(snap: try snap(.saved, policy: short), assetID: UUID())
        let replay = StoredPhoto(snap: try snap(.replay), assetID: UUID())
        for photo in [saved, replay] {
            state.recordPhoto(photo, outgoing: false)
            state.receipts[.message(sender: me, id: photo.snap.messageID)] = photo.snap.expiresAt
        }
        XCTAssertNil(state.history[saved.id]?.deadline)
        state.contacts[me]?.changed = true
        state.markSeen(saved.id, at: sent)
        XCTAssertEqual(state.sweepPhotos(at: sent + 600), sent + 86_400)
        XCTAssertEqual(state.history[saved.id]?.isUnread, true)
        state.contacts[me]?.changed = false
        state.markSeen(saved.id, at: sent + 600)
        state.spend(replay, at: sent + 700)
        XCTAssertEqual(state.history[replay.id]?.isUnread, false)
        XCTAssertEqual(state.history[replay.id]?.deadline, sent + 86_400)
        XCTAssertEqual(state.sweepPhotos(at: sent + 700), sent + 900)
        XCTAssertEqual(state.sweepPhotos(at: sent + 900), sent + 86_400)
        XCTAssertTrue(state.inbox.isEmpty)
        XCTAssertTrue(state.attachmentIDs.isEmpty)
        XCTAssertEqual(state.receipts.count, 2)
        let setting = try XCTUnwrap(state.history.values.first { $0.content == .setting })
        XCTAssertEqual(Set(state.history.keys), [setting.id, replay.id])
        XCTAssertNil(state.sweepPhotos(at: sent + 86_400))
        XCTAssertEqual(state.history, [setting.id: setting])
        XCTAssertTrue(state.receipts.isEmpty)
    }

    func testEarlierPhotoOrControlRepositionsNoticeWithoutChangingReadOrSendStatus() throws {
        var state = device(talkingTo: me)
        let other = UUID(), otherText = UUID(), text = UUID(), control = UUID()
        state.contacts[other] = Contact(card: Card(id: other, identityKey: Data()),
                                        isFriend: true, localVerified: true, remoteVerified: true)
        let dayTwo: Int64 = 88_000_000
        state.record(.text("later"), id: text, peer: me, issuedAt: dayTwo, outgoing: false, policy: short)
        state.record(.text("different chat"), id: otherText, peer: other, issuedAt: dayTwo, outgoing: false,
                     policy: ChatPolicy(duration: .never, revision: 1, author: other))
        let notice = try XCTUnwrap(state.history.values.first { $0.peer == me && $0.content == .setting })
        state.markSeen(notice.id, at: sent)
        state.recordPhoto(StoredPhoto(snap: try snap(.saved, policy: short), assetID: UUID()), outgoing: false)
        XCTAssertEqual(state.history[notice.id]?.issuedAt, 1_000_000)
        state.record(.setting, id: control, peer: me, issuedAt: 500_000, outgoing: false, policy: short)
        state.record(.setting, id: UUID(), peer: me, issuedAt: 500_000, outgoing: false, policy: short)
        XCTAssertEqual(state.history[notice.id]?.issuedAt, 500_000)
        XCTAssertEqual(state.history[notice.id]?.seenAt, sent)
        XCTAssertNil(state.history[notice.id]?.status)
        XCTAssertEqual(state.history.values.filter { $0.content == .setting }.count, 2)
        XCTAssertEqual(state.history[text]?.issuedAt, dayTwo)
    }
}
