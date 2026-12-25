import CryptoKit
import UIKit
import XCTest
@testable import Mirage

/// Two friends update from the shipped Build 6. Its own code stored everything in Build6Vault.plist.
/// The author was offline with one of everything queued.
@MainActor
final class Build6VaultTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Phone: Decodable {
            let card: Card
            let key: Data
            let files: [String: Data]
        }
        let writtenAt: Date
        let author: Phone
        let friend: Phone
        let group: Data
        let reservation: Data
    }

    private var fixture: Fixture!
    private let mail = ClipRelay()
    private var namespaces: [UUID] = []
    /// Soon after the update. Everything queued has a day to arrive.
    private var now: Date { fixture.writtenAt + 60 }

    override func setUp() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Build6Vault", withExtension: "plist"))
        fixture = try PropertyListDecoder().decode(Fixture.self, from: Data(contentsOf: file))
    }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: folder(id))
        }
    }

    private func folder(_ namespace: UUID) -> URL { URL.applicationSupportDirectory.appending(path: namespace.uuidString) }

    /// Put back the files and the key that Build 6 left, then open them with this build.
    private func update(_ stored: Fixture.Phone) throws -> GroupPhone {
        let namespace = UUID()
        namespaces.append(namespace)
        for (path, bytes) in stored.files {
            let file = folder(namespace).appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        try DeviceKey(account: namespace.uuidString).create(SymmetricKey(data: stored.key))
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { [mail] in try await mail.respond($0) }
        return GroupPhone(namespace: namespace, card: stored.card, vault: try Vault(namespace: namespace), relay: relay)
    }

    private func drain(_ phone: GroupPhone) async throws {
        for _ in 0..<8 {
            if try await !phone.exchange.sync(now: now) { return }
        }
        XCTFail("Still busy")
    }

    private func item(_ content: ChatItem.Content, in state: LocalState, group: Bool, outgoing: Bool) throws -> ChatItem {
        let found = state.history.values.filter { $0.content == content && ($0.group != nil) == group && $0.outgoing == outgoing }
        XCTAssertEqual(found.count, 1, "\(content)")
        return try XCTUnwrap(found.first)
    }

    private func viewer(_ phone: GroupPhone, in thread: ConversationID) async throws -> Viewer {
        let viewer = Viewer(vault: phone.vault, wall: { [now] in now }, monotonic: { .now })
        viewer.update(try await phone.vault.inspect { VerifiedThread(for: thread, state: $0, vault: $1) }, deadline: nil)
        return viewer
    }

    private func assertPhoto(_ item: ChatItem, on phone: GroupPhone, is color: [Double], _ name: String) async throws {
        let viewer = try await viewer(phone, in: item.conversation)
        defer { viewer.setActive(false) }
        let image = try await viewer.open(item.id, now: now)
        XCTAssertEqual([image.width, image.height], [40, 30], name)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        for (value, expected) in zip(pixel, color) { XCTAssertEqual(Double(value) / 255, expected, accuracy: 0.05, name) }
    }

    private func assertPlays(_ item: ChatItem, on phone: GroupPhone, _ name: String) async throws {
        let copy = try await phone.state().videos[item.id]
        let descriptor = try XCTUnwrap(copy, name)
        XCTAssertTrue(descriptor.quality == .hd60 && !descriptor.hasAudio && descriptor.caption == nil, name)
        let viewer = try await viewer(phone, in: item.conversation)
        defer { viewer.setActive(false) }
        try await viewer.openVideo(item.id, now: now)
        let player = try XCTUnwrap(viewer.video, name)
        await player.play()
        XCTAssertNotNil(player.layer.player?.currentItem, name)
    }

    /// Every value that Build 6 stored and this build lost or changed. Swift writes sets, and dictionaries
    /// without text keys, as lists in any order.
    private func lost(_ old: Any, in new: Any, at path: String = "") -> [String] {
        if let old = old as? [String: Any], let new = new as? [String: Any] {
            return old.flatMap { key, value in
                new[key].map { lost(value, in: $0, at: path + "/" + key) } ?? [path + "/" + key]
            }
        }
        if let old = old as? [Any], let new = new as? [Any] {
            var rest = new
            for value in old {
                guard let index = rest.firstIndex(where: { lost(value, in: $0).isEmpty }) else { return [path] }
                rest.remove(at: index)
            }
            return rest.isEmpty ? [] : [path]
        }
        return (old as? NSObject) == (new as? NSObject) ? [] : [path]
    }

    func testOpeningAndSavingLosesNothing() async throws {
        for (name, stored) in [("author", fixture.author), ("friend", fixture.friend)] {
            let phone = try update(stored)
            let box = try AES.GCM.SealedBox(combined: XCTUnwrap(stored.files["snapshot"]))
            let old = try PropertyListSerialization.propertyList(
                from: AES.GCM.open(box, using: SymmetricKey(data: stored.key)), format: nil)
            // As opened, and again after this build has written its own snapshot.
            for step in ["opened", "saved"] {
                let state = try await Vault(namespace: phone.namespace).inspect { state, _ in state }
                let new = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(state), format: nil)
                XCTAssertEqual(lost(old, in: new), [], "\(name) \(step)")
                for (path, bytes) in stored.files where path != "snapshot" {
                    XCTAssertEqual(try? Data(contentsOf: folder(phone.namespace).appending(path: path)), bytes, "\(name) \(step)")
                }
                // Build 6 had no such value. Without any change the file would stay as it is.
                try await phone.vault.transaction { $0.cameraRollExplained = true }
            }
            let rewritten = try Data(contentsOf: folder(phone.namespace).appending(path: "snapshot"))
            XCTAssertNotEqual(rewritten, stored.files["snapshot"], name)
        }
    }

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
        let snap = try item(.photo(retention: .once, seconds: 10), in: state, group: false, outgoing: false)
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
        try await mail.clips.resume(XCTUnwrap(half.uploadID), reservation: fixture.reservation, parts: [0: part])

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
        try await assertPhoto(item(.photo(retention: .once, seconds: 5), in: received, group: false, outgoing: false),
                              on: friend, is: [0.5, 0, 0.5], "view once")
        let clips = received.history.values.filter { !$0.outgoing && received.videos[$0.id] != nil }
        XCTAssertEqual(Set(clips.map { $0.group != nil }), [false, true])
        XCTAssertEqual(clips.count, 2)
        for clip in clips { try await assertPlays(clip, on: friend, clip.group == nil ? "direct" : "group") }
        let opened = try item(.photo(retention: .once, seconds: 10), in: received, group: false, outgoing: true)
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
