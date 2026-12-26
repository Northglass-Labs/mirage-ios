import XCTest
@testable import Mirage

/// Two friends update from the shipped Build 6. Its own code stored everything in Build6Vault.plist.
/// The author was offline with one of everything queued.
@MainActor
final class Build6VaultTests: OldVaultCase {
    override func setUp() async throws { try load("Build6Vault") }

    func testOpeningAndSavingLosesNothing() async throws { try await checkNothingIsLost() }

    func testChatsAndSavedMediaOpen() async throws {
        let phone = try update(fixture.author), friend = fixture.friend.card.id
        let state = try await phone.state()
        XCTAssertEqual(try state.enrolled().card, fixture.author.card)
        XCTAssertTrue(state.canMessage(friend, in: .direct(friend)))
        XCTAssertEqual(state.policy(for: friend), ChatPolicy(duration: .sevenDays, revision: 1, author: phone.id))
        let group = try XCTUnwrap(state.groups.values.first)
        XCTAssertTrue(state.groups.count == 1 && group.active && group.title == "Build 6 group")
        XCTAssertEqual(try state.audience(for: group.roster.id).members.count, 3)
        XCTAssertEqual(state.history.count, 14)
        for thread in [ConversationID.direct(friend), .group(group.roster.id)] {
            let shown = try await phone.vault.inspect { VerifiedThread(for: thread, state: $0, vault: $1)?.items.count }
            XCTAssertEqual(shown, thread == .direct(friend) ? 9 : 5)
        }

        let saved = ChatItem.Content.photo(retention: .saved, seconds: nil)
        for (inGroup, received, own) in [(false, [1.0, 0, 0], [1, 0.5, 0]), (true, [0, 1, 0], [0.6, 0.4, 0.2])] {
            let name = inGroup ? "group" : "direct"
            _ = try item(.text(inGroup ? "Received group text" : "Received text"), in: state, group: inGroup, outgoing: false)
            _ = try item(.text(inGroup ? "Queued group text" : "Queued text"), in: state, group: inGroup, outgoing: true)
            let photo = try item(saved, in: state, group: inGroup, outgoing: false)
            XCTAssertTrue(photo.isUnread, name)
            // Its sender couldn't be told.
            XCTAssertNotEqual(state.saveSupport(for: photo, at: now), .ready, name)
            try await assertPhoto(photo, on: phone, is: received, name + " received")
            try await assertPhoto(item(saved, in: state, group: inGroup, outgoing: true), on: phone, is: own, name + " queued")
        }
        let clips = state.history.values.filter { state.videos[$0.id] != nil }
        XCTAssertEqual(Set(clips.map(\.outgoing)), [false, true])
        XCTAssertEqual(clips.count, 2)
        for clip in clips { try await assertPlays(clip, on: phone, clip.outgoing ? "queued" : "received") }

        // A snap that Build 6 opened stays spent.
        let snap = try item(.photo(retention: .replay, seconds: 10), in: state, group: false, outgoing: false)
        let viewer = try await viewer(phone, in: .direct(friend))
        do {
            _ = try await viewer.open(snap.id, now: now)
            XCTFail("Opened a spent snap")
        } catch Viewer.Failure.unavailable {}
        viewer.setActive(false)
    }

    func testQueuedSendsArrive() async throws {
        let author = try update(fixture.author), friend = try update(fixture.friend)
        let before = try await author.state()
        let direct = try XCTUnwrap(before.contacts[friend.id]?.outbox)
        XCTAssertEqual(direct.count, 3)
        XCTAssertEqual(before.groupOutbox.count, 2)
        XCTAssertEqual(before.videoOutbox.count, 2)
        XCTAssertEqual(before.pendingOpens?.count, 1)
        XCTAssertTrue(before.videoOutbox.values.allSatisfy { $0.isSealed && !$0.submitted })
        let (id, half) = try XCTUnwrap(before.videoOutbox.first { $0.value.batch != nil })
        XCTAssertEqual(half.lastPart, 0)
        let part = try XCTUnwrap(fixture.author.files["videos/committed/\(id.uuidString)/0.part"])
        try await mail.clips.groups.restore(fixture.group)
        try await mail.clips.resume(XCTUnwrap(half.uploadID), reservation: XCTUnwrap(fixture.reservation), parts: [0: part])

        try await drain(author)
        let after = try await author.state()
        XCTAssertTrue(after.contacts[friend.id]?.outbox.isEmpty == true && after.groupOutbox.isEmpty && after.videoOutbox.isEmpty)
        XCTAssertEqual(after.pendingOpens?.isEmpty, true)
        XCTAssertEqual(after.history.values.filter(\.outgoing).map(\.status), Array(repeating: .sent, count: 8))
        // Build 6 sealed these packets, so they went out as they were. Only the group video had its part up.
        let sends = await mail.sends, uploads = await mail.clips.groups.uploads.map(\.delivery)
        XCTAssertEqual(sends.count, direct.count + 1, "Expected the queued messages and one open receipt")
        for queued in direct {
            let sent = try XCTUnwrap(sends.first { $0.deliveryID == queued.deliveryID.relayID })
            XCTAssertEqual(sent.packet, queued.packet.bytes)
            XCTAssertEqual(sent.ciphertext, queued.attachmentID.flatMap { fixture.author.files[$0.uuidString] })
        }
        XCTAssertEqual(Set(uploads.map(\.packet)), Set(before.groupOutbox.values.flatMap { $0.packets.values.map(\.packet) }))
        XCTAssertEqual(uploads.count, 4)
        let commits = try await mail.clips.commits.map { try JSONDecoder().decode(Commit.self, from: $0) }
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(Set(commits.flatMap(\.deliveries).map(\.packet)),
                       Set(before.videoOutbox.values.flatMap { $0.copies.compactMap(\.packet?.packet) }))
        let parts = await mail.clips.uploaded
        XCTAssertEqual(parts, [0])

        // The friend updated too, and can open all of it.
        try await drain(friend)
        let received = try await friend.state()
        _ = try item(.text("Queued text"), in: received, group: false, outgoing: false)
        _ = try item(.text("Queued group text"), in: received, group: true, outgoing: false)
        let saved = ChatItem.Content.photo(retention: .saved, seconds: nil)
        try await assertPhoto(item(saved, in: received, group: false, outgoing: false), on: friend, is: [1, 0.5, 0], "direct")
        try await assertPhoto(item(saved, in: received, group: true, outgoing: false), on: friend, is: [0.6, 0.4, 0.2], "group")
        try await assertPhoto(item(.photo(retention: .replay, seconds: 5), in: received, group: false, outgoing: false),
                              on: friend, is: [0.5, 0, 0.5], "view once")
        let clips = received.history.values.filter { !$0.outgoing && received.videos[$0.id] != nil }
        XCTAssertEqual(Set(clips.map { $0.group != nil }), [false, true])
        XCTAssertEqual(clips.count, 2)
        for clip in clips { try await assertPlays(clip, on: friend, clip.group == nil ? "direct" : "group") }
        let opened = try item(.photo(retention: .replay, seconds: 10), in: received, group: false, outgoing: true)
        XCTAssertEqual(opened.openedBy, [author.id])

        // The Signal sessions go on from where Build 6 left them.
        for (from, to) in [(friend, author), (author, friend)] {
            let body = "After the update \(UUID())"
            let policy = try await from.state().policy(for: to.id)
            _ = try await from.exchange.sendText(body, to: to.id, expectedPolicy: policy)
            try await from.sync()
            try await to.sync()
            _ = try await item(.text(body), in: to.state(), group: false, outgoing: false)
        }
    }

    private struct Commit: Decodable { let deliveries: [Envelope] }
}
