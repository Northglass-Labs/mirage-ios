import Foundation
import SignalKit
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class SaveNoticeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    private let day: TimeInterval = 86_400

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    // MARK: Setup

    private func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    private func phones() async throws -> [GroupPhone] {
        let (a, b, c, d) = try await mail.groups.phones(namespaces)
        await mail.ignoreReceipts(of: [a, b, c, d])
        return try [a, b, c, d].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
    }

    private func photo() throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) })
    }

    /// B holds a photo that A sent as Save in chat, and knows that A has Build 7.
    private func friends() async throws -> (GroupPhone, GroupPhone, UUID) {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        return (a, b, try await send(from: a, to: b))
    }

    private func send(from sender: GroupPhone, to recipient: GroupPhone, onBuild6: Bool = false) async throws -> UUID {
        let message = try await sender.exchange.send(photo(), to: recipient.id, seconds: nil, retention: .saved,
                                                     expectedPolicy: .initial)
        if onBuild6 { try await useBuild6Format(message, on: sender) }
        for phone in [sender, recipient, sender] { try await phone.sync() }
        return message
    }

    /// B and C are members who know each other only from the group.
    private func club(_ all: [GroupPhone]) async throws -> GroupAudience {
        let (a, b, c) = (all[0], all[1], all[2])
        let id = try await a.service.create(title: "Club", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        try await b.verify(c, in: id)
        try await c.verify(b, in: id)
        for phone in [b, c, b, a] { try await phone.sync() }
        return try await a.state().audience(for: id)
    }

    private func share(from phone: GroupPhone, to roster: GroupAudience, with others: [GroupPhone],
                       onBuild6: Bool = false) async throws -> UUID {
        let message = try await phone.exchange.sendGroup(.photo(photo(), seconds: nil, retention: .saved), expected: roster)
        if onBuild6 { try await useBuild6Format(message, on: phone) }
        for phone in [phone] + others { try await phone.sync() }
        return message
    }

    /// Replace a queued photo's packets with the ones Build 6 would have sealed.
    private func useBuild6Format(_ message: UUID, on phone: GroupPhone) async throws {
        try await phone.vault.transaction { state, vault in
            let photo = try XCTUnwrap(state.inbox.first { $0.snap.messageID == message }), snap = photo.snap
            let engine = SignalEngine(id: phone.id, records: state.records, pins: state.contacts.mapValues(\.card.identityKey))
            if let send = state.groupOutbox[message] {
                var batch = send.batch, packets = send.packets
                let targets = try XCTUnwrap(state.history[photo.id]?.openTargets)
                for (index, entry) in batch.entries.enumerated() {
                    let peer = entry.recipient.id
                    let sender = try XCTUnwrap(send.members.first { $0.id == phone.id })
                    let owner = try XCTUnwrap(send.members.first { $0.id == peer })
                    let copy = try Snap(senderID: phone.id, recipientID: peer, issuedAt: snap.issuedAt, digest: snap.digest,
                                        key: snap.key, seconds: snap.seconds, retention: .saved, messageID: message,
                                        attachmentID: snap.attachmentID, policy: snap.policy, groupID: batch.groupID,
                                        openToken: targets[peer]?.token)
                    let context = GroupMessageContext(groupID: batch.groupID, revision: batch.revision, messageID: message,
                                                      sender: sender, owner: owner)
                    let payload = GroupPacket(version: 1, context: context, deliveryID: entry.deliveryID,
                                              issuedAt: snap.issuedAt, expiresAt: snap.expiresAt, payload: .photo(copy))
                    let packet = try ControlPacket(engine.seal(Build6.encode(payload, as: Build6.GroupPacket.self), to: peer))
                    packets[peer.relayID] = packet
                    batch.entries[index].digest = try packet.delivery(
                        to: peer, id: entry.deliveryID, expiresAt: batch.expiresAt, attachment: snap.attachmentID,
                        bytes: vault.read(photo.id)).digest(sender: phone.id)
                }
                state.groupOutbox[message] = GroupSend(batch: batch, members: send.members, generations: send.generations,
                                                       localID: send.localID, attachmentID: send.attachmentID,
                                                       packets: packets, timer: nil, progress: send.progress)
            } else {
                let peer = snap.recipientID
                let packet = try engine.seal(Build6.encode(snap, as: Build6.Snap.self), to: peer)
                state.contacts[peer]?.outbox = [Outgoing(deliveryID: message, expiresAt: snap.expiresAt,
                                                         packet: packet, attachmentID: photo.id)]
            }
            state.records = try engine.records()
        }
    }

    private func item(_ phone: GroupPhone, _ message: UUID) async throws -> ChatItem {
        let state = try await phone.state()
        return try XCTUnwrap(state.history.values.first { !$0.isNotice && $0.reference?.message == message })
    }

    private func prepare(_ message: UUID, on phone: GroupPhone, now: Date = Date()) async throws -> UUID {
        let id = try await item(phone, message).id, now = ms(now)
        return try await unwrap(phone.vault.transaction { try $0.prepareSaveNotice(for: id, now: now) })
    }

    private func finish(_ notice: UUID, on phone: GroupPhone, succeeded: Bool = true, now: Date = Date()) async throws {
        let now = ms(now)
        try await phone.vault.transaction { $0.finishSave(notice, succeeded: succeeded, now: now) }
    }

    @discardableResult
    private func save(_ message: UUID, on phone: GroupPhone, now: Date = Date()) async throws -> UUID {
        let notice = try await prepare(message, on: phone, now: now)
        try await finish(notice, on: phone, now: now)
        return notice
    }

    /// It appears on this phone's screen, and its sender is told.
    private func open(_ message: UUID, on phone: GroupPhone) async throws {
        let id = try await item(phone, message).id
        try await phone.vault.transaction { state in
            state.markSeen(id, at: Date())
            state.noteSnapDisplayed(id, at: Date())
        }
        try await phone.sync()
    }

    /// How many sent items a phone still remembers at a later time.
    private func remembered(_ state: LocalState, at date: Date) -> Int {
        var state = state
        _ = state.sweepPhotos(at: date)
        return state.sentRecords?.count ?? 0
    }

    /// XCTUnwrap can't wait for its argument.
    private func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    private func rows(_ phone: GroupPhone) async throws -> [ChatItem] { try await rows(phone.state()) }

    private func rows(_ state: LocalState) -> [ChatItem] {
        state.history.values.filter { if case .savedNotice = $0.content { true } else { false } }
    }

    private func waiting(_ phone: GroupPhone) async throws -> [PendingEvent] {
        try await (phone.state().pendingEvents ?? [:]).values.sorted { $0.expiresAt < $1.expiresAt }
    }

    /// Its own timer, or the person deleting it.
    private func lose(_ message: UUID, on phone: GroupPhone, deleting: Bool) async throws {
        let item = try await item(phone, message)
        try await phone.vault.transaction { state in
            if deleting { state.removePhoto(assetID: item.id) }
            else {
                state.markSeen(item.id, at: Date())
                let end = try XCTUnwrap(state.history[item.id]?.deadline)
                _ = state.sweepPhotos(at: end)
            }
            XCTAssertNil(state.history[item.id])
            XCTAssertTrue(state.inbox.isEmpty && state.attachmentIDs.isEmpty)
        }
    }

    private func reopened(_ phone: GroupPhone) throws -> GroupPhone {
        GroupPhone(namespace: phone.namespace, card: phone.card, vault: try Vault(namespace: phone.namespace), relay: phone.relay)
    }

    private func event(_ kind: ChatEvent.Kind, from sender: UUID, to recipient: UUID, group: UUID? = nil,
                       issued: Int64? = nil) -> ChatEvent {
        let issued = issued ?? ms(Date())
        return ChatEvent(deliveryID: UUID(), issuedAt: issued, expiresAt: issued + Snap.lifetimeMilliseconds,
                         sender: sender, recipient: recipient, groupID: group, kind: kind)
    }

    /// Seal and send an event directly, as a modified client could.
    private func deliver(_ event: ChatEvent, from sender: GroupPhone, to recipient: GroupPhone,
                         expiry: Int64? = nil) async throws {
        let (account, envelope) = try await sender.vault.transaction { state in
            let engine = SignalEngine(id: sender.id, records: state.records,
                                      pins: [recipient.id: recipient.card.identityKey])
            let packet = try ControlPacket(engine.seal(event.encode(), to: recipient.id))
            state.records = try engine.records()
            return (try state.enrolled(), packet.delivery(to: recipient.id, id: event.deliveryID,
                                                            expiresAt: expiry ?? event.expiresAt))
        }
        _ = try await sender.relay.authenticated(account).post(.send, envelope, as: Empty.self)
    }

    /// Read an authentic event. Its delivery is finished with, whatever happens to it.
    private func read(_ event: ChatEvent, in state: inout LocalState, ready: Set<UUID> = []) throws {
        XCTAssertTrue(try state.acceptEvent(event, from: event.sender, delivery: event.deliveryID,
                                            expiry: event.expiresAt, now: ms(Date()), ready: ready))
    }

    // MARK: What can be saved

    func testOnlySaveInChatMediaCanBeSaved() async throws {
        let (a, b, _) = try await friends()
        for (retention, seconds) in [(Retention.once, nil), (.replay, nil), (.saved, 5)] as [(Retention, Int?)] {
            _ = try await a.exchange.send(photo(), to: b.id, seconds: seconds, retention: retention, expectedPolicy: .initial)
        }
        _ = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        _ = try await a.exchange.setDuration(.sevenDays, for: b.id)
        for phone in [a, b] { try await phone.sync() }
        let now = ms(Date())
        for phone in [a, b] {
            var state = try await phone.state()
            let peer = phone.id == a.id ? b.id : a.id
            for retention in [Retention.once, .saved] {
                let id = UUID(), message = UUID(), policy: ChatPolicy? = retention == .saved ? .initial : nil
                state.record(.video(retention: retention, playback: .once, durationMS: 3_000), id: id, peer: peer,
                             issuedAt: now, outgoing: phone.id == a.id, policy: policy,
                             temporaryExpiry: retention == .saved ? nil : Date() + 60, message: message)
                state.videos[id] = VideoDescriptor(
                    manifest: VideoManifest(parts: []), key: Data(), sender: a.card, recipient: b.card, context: nil,
                    messageID: message, deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds,
                    quality: .uhd30, hasAudio: true, durationMS: 3_000, retention: retention, playback: .once, policy: policy)
            }
            XCTAssertEqual(state.history.count, 8)
            for item in state.history.values {
                let expected: Bool = switch item.content {
                case .photo(.saved, _), .video(.saved, _, _): true
                default: false
                }
                for seen in [false, true] {
                    var state = state
                    // Opening a snap, or being about to replay one, changes nothing.
                    if seen { state.markSeen(item.id, at: Date()) }
                    let current = try XCTUnwrap(state.history[item.id])
                    XCTAssertEqual(state.canSaveToCameraRoll(current), expected, "\(item.content)")
                    guard expected else {
                        XCTAssertThrowsError(try state.prepareSaveNotice(for: item.id, now: now))
                        XCTAssertNil(state.pendingEvents)
                        continue
                    }
                    let notice = try state.prepareSaveNotice(for: item.id, now: now)
                    XCTAssertEqual(notice == nil, item.outgoing, "Nobody else is told about your own media")
                    XCTAssertEqual(state.pendingEvents?.count, item.outgoing ? nil : 1)
                }
            }
        }
    }

    func testExpiredOrUntellableMediaCannotBeSaved() async throws {
        let (a, b, message) = try await friends()
        let photo = try await item(b, message)
        let state = try await b.state(), now = Date()
        XCTAssertEqual(state.saveSupport(for: photo, at: now), .ready)

        var seen = state
        seen.markSeen(photo.id, at: now)
        let read = try XCTUnwrap(seen.history[photo.id])
        XCTAssertEqual(seen.saveSupport(for: read, at: now + day - 1), .ready)
        XCTAssertEqual(seen.saveSupport(for: read, at: now + day), .unavailable)
        XCTAssertThrowsError(try seen.prepareSaveNotice(for: photo.id, now: ms(now + day + 1)))

        // The sender could not be told.
        var older = try state.without(["takesSaveNotices", "build7Peers"])
        XCTAssertEqual(older.saveSupport(for: photo, at: now), .needsUpdate)
        XCTAssertFalse(older.canSaveToCameraRoll(photo))
        XCTAssertThrowsError(try older.prepareSaveNotice(for: photo.id, now: ms(now)))
        XCTAssertNil(older.pendingEvents)
        var unnamed = state
        unnamed.history[photo.id]?.directMessage = nil
        XCTAssertFalse(unnamed.canSaveToCameraRoll(try XCTUnwrap(unnamed.history[photo.id])))
        XCTAssertThrowsError(try unnamed.prepareSaveNotice(for: photo.id, now: ms(now)))
        var suspended = state
        suspended.suspend(a.id)
        XCTAssertEqual(suspended.saveSupport(for: photo, at: now), .unavailable)
        suspended.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
        XCTAssertEqual(suspended.saveSupport(for: photo, at: now), .unavailable, "It came from the earlier identity")
        XCTAssertThrowsError(try older.prepareSaveNotice(for: UUID(), now: ms(now)))
    }

    // Build 6 kept no message ID for a direct item. It still gets the reason any other old item gets.
    func testDirectMediaReceivedOnBuild6SaysWhyItCannotBeSaved() async throws {
        let (a, b, message) = try await friends()
        for retention in [Retention.once, .replay] {
            _ = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: retention, expectedPolicy: .initial)
        }
        for phone in [a, b] { try await phone.sync() }
        let id = try await item(b, message).id, now = Date()
        var state = try await b.state()
        let video = UUID(), issued = ms(now)
        state.record(.video(retention: .saved, playback: .once, durationMS: 3_000), id: video, peer: a.id,
                     issuedAt: issued, outgoing: false, policy: .initial, message: UUID())
        let part = VideoManifest.Part(index: 0, size: 100, digest: Data(repeating: 1, count: 32))
        state.videos[video] = VideoDescriptor(
            manifest: VideoManifest(parts: [part]), key: Data(repeating: 1, count: 32), sender: a.card, recipient: b.card, context: nil,
            messageID: UUID(), deliveryID: UUID(), issuedAt: issued, expiresAt: issued + Snap.lifetimeMilliseconds,
            quality: .uhd30, hasAudio: true, durationMS: 3_000, retention: .saved, playback: .once, policy: .initial)
        state = try state.without(["directMessage", "directGeneration", "takesSaveNotices", "build7Peers"])
        XCTAssertEqual(state.history.count, 4)
        for known in [false, true] {
            if known { state.build7Peers = [a.id] }
            for item in state.history.values {
                XCTAssertNil(item.reference)
                let isSaved = [id, video].contains(item.id)
                var state = state
                XCTAssertEqual(state.saveSupport(for: item, at: now), !isSaved ? .unavailable : known ? .sentBeforeUpdate : .needsUpdate,
                               "\(item.content), known \(known)")
                XCTAssertFalse(state.canSaveToCameraRoll(item))
                XCTAssertThrowsError(try state.prepareSaveNotice(for: item.id, now: ms(now)))
                XCTAssertNil(state.pendingEvents)
                state.markSeen(item.id, at: now)
                let seen = try XCTUnwrap(state.history[item.id])
                XCTAssertEqual(state.saveSupport(for: seen, at: now + day), .unavailable, "Its timer has ended")
                state.suspend(a.id)
                XCTAssertEqual(state.saveSupport(for: seen, at: now), .unavailable)
            }
        }
    }

    func testGroupMediaCanBeSavedWhileItsAuthorIsStillThere() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        await mail.downgrade(c.id)
        let roster = try await club(all)
        let fromA = try await share(from: a, to: roster, with: [b, c])
        let fromC = try await share(from: c, to: roster, with: [a, b], onBuild6: true)
        let state = try await b.state()
        let (first, second) = try await (item(b, fromA), item(b, fromC))
        XCTAssertEqual(state.saveSupport(for: first, at: Date()), .ready)
        XCTAssertEqual(state.saveSupport(for: second, at: Date()), .needsUpdate, "Someone else's version says nothing about C")
        let own = try await item(a, fromA)
        let mine = try await a.state()
        XCTAssertEqual(mine.saveSupport(for: own, at: Date()), .ready)

        var gone = state
        gone.build7Peers = [a.id, c.id]
        XCTAssertEqual(gone.saveSupport(for: second, at: Date()), .sentBeforeUpdate)
        let old = try XCTUnwrap(gone.groups[roster.id]).roster
        gone.groups[roster.id]?.reconcile(GroupAudience(id: old.id, revision: 2, members: old.members.filter { $0.id != c.id },
                                                        policy: old.policy))
        XCTAssertEqual(gone.saveSupport(for: second, at: Date()), .unavailable)
        XCTAssertEqual(gone.saveSupport(for: first, at: Date()), .ready)
    }

    // Build 6 forgets what it sent, and its update can't recognize an item that had already gone. One that
    // arrives after the update may be such an item too.
    func testMediaSentFromBuild6CanNeverBeSaved() async throws {
        for isGroup in [false, true] {
            let all = try await phones()
            let (a, b) = (all[0], all[1])
            await mail.downgrade(a.id)
            var roster: GroupAudience?
            if isGroup { roster = try await club(all) }
            func next(onBuild6: Bool = true) async throws -> UUID {
                guard let roster else { return try await send(from: a, to: b, onBuild6: onBuild6) }
                return try await share(from: a, to: roster, with: [b], onBuild6: onBuild6)
            }
            let early = try await next(), now = Date()
            var state = try await b.state()
            let first = try await item(b, early)
            XCTAssertEqual(state.saveSupport(for: first, at: now), .needsUpdate, "group \(isGroup)")
            await mail.upgrade(a.id)
            try await b.sync()
            let late = try await next(), marked = try await next(onBuild6: false)
            state = try await b.state()
            let second = try await item(b, late), third = try await item(b, marked)
            // Earlier Build 7 commits noted on the item that its author's version was known.
            let earlier = try state.rewritten { fields in
                fields["content"] == nil ? fields : fields.merging(["authorHadBuild7": true]) { $1 }
            }
            for var state in [state, earlier] {
                XCTAssertEqual(state.history.count, 3)
                for old in [first, second] {
                    XCTAssertEqual(state.saveSupport(for: try XCTUnwrap(state.history[old.id]), at: now), .sentBeforeUpdate,
                                   "group \(isGroup)")
                    XCTAssertThrowsError(try state.prepareSaveNotice(for: old.id, now: ms(now)))
                }
                XCTAssertNil(state.pendingEvents)
                XCTAssertEqual(state.saveSupport(for: try XCTUnwrap(state.history[third.id]), at: now), .ready)
                XCTAssertNotNil(try state.prepareSaveNotice(for: third.id, now: ms(now)))
            }
            try await tearDown()
        }
    }

    // A new friend's first photo arrives before this phone has asked which version they have.
    func testMarkedMediaCanBeSavedAndItsNoticeWaitsForTheVersion() async throws {
        for isGroup in [false, true] {
            let all = try await phones()
            let (a, b, start) = (all[0], all[1], Date())
            await mail.downgrade(a.id)
            let message = if isGroup { try await share(from: a, to: club(all), with: [b]) } else { try await send(from: a, to: b) }
            var state = try await b.state()
            let copy = try await item(b, message)
            XCTAssertEqual(state.saveSupport(for: copy, at: start), .ready, "group \(isGroup)")
            // The mark is A's own word about this item, and says nothing about what else A takes.
            XCTAssertNotEqual(state.build7Peers?.contains(a.id), true)

            let before = await mail.sends(to: a.id).count
            try await save(message, on: b, now: start)
            for wait in [0, 600, day + 60, 2 * day] { try await b.sync(now: start + wait) }
            var sent = await mail.sends(to: a.id).count
            XCTAssertEqual(sent, before, "Never to a version that can't read it")
            state = try await b.state()
            XCTAssertNotEqual(state.build7Peers?.contains(a.id), true)
            var left = try await waiting(b)
            XCTAssertEqual(left.count, 1)
            XCTAssertNil(left.first?.packet)

            await mail.upgrade(a.id)
            let later = start + 2 * day + 60
            for phone in [b, b, a, a, b] { try await phone.sync(now: later) }
            sent = await mail.sends(to: a.id).count
            XCTAssertEqual(sent, before + 1, "group \(isGroup)")
            let told = try await rows(a)
            XCTAssertEqual(told.map(\.content), [.savedNotice(.photo)])
            left = try await waiting(b)
            XCTAssertTrue(left.isEmpty)
            try await tearDown()
        }
    }

    func testBuild6ReadsMarkedPhotosAsItAlwaysDid() async throws {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let roster = try await club(all)
        func opened(_ envelope: Envelope) async throws -> Data {
            let engine = try await SignalEngine(id: b.id, records: b.state().records, pins: [a.id: a.card.identityKey])
            return try engine.open(Packet(kind: envelope.kind, bytes: envelope.packet), from: a.id)
        }
        for retention in Retention.allCases {
            let marked = retention == .saved
            _ = try await a.exchange.send(photo(), to: b.id, seconds: 5, retention: retention, expectedPolicy: .initial)
            try await a.sync()
            let direct = try await unwrap(mail.sends(to: b.id).last)
            try await Build6.assertReads(opened(direct), as: Build6.Snap.self, marked: marked, "direct \(retention)")
            try await b.sync()

            _ = try await a.exchange.sendGroup(.photo(photo(), seconds: nil, retention: retention), expected: roster)
            try await a.sync()
            let uploads = await mail.requests.compactMap { try? JSONDecoder().decode(GroupUpload.self, from: $0).delivery }
            let group = try XCTUnwrap(uploads.last { $0.recipient == b.id.relayID })
            try await Build6.assertReads(opened(group), as: Build6.GroupPacket.self, marked: marked, "group \(retention)")
            try await b.sync()
        }
        let received = try await b.state().inbox
        XCTAssertEqual(received.count, 6)
        for request in await mail.requests { XCTAssertNil(request.range(of: Data("takesSaveNotices".utf8))) }
    }

    // MARK: Around a save

    func testNoticeIsStoredBeforeTheSaveAndSentAfterIt() async throws {
        let (a, b, message) = try await friends()
        let notice = try await prepare(message, on: b)
        var events = try await waiting(b)
        XCTAssertEqual(events.map(\.kind), [.saved(notice: notice, ItemReference(author: a.id, message: message), .photo)])
        // A long export goes on while the app syncs.
        try await b.sync()
        var sent = await mail.sends(to: a.id)
        XCTAssertTrue(sent.isEmpty)
        try await finish(notice, on: b)
        for phone in [b, a] { try await phone.sync() }
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        let told = try await rows(a)
        XCTAssertEqual(told.map(\.content), [.savedNotice(.photo)])
        events = try await waiting(b)
        XCTAssertEqual(events.count, 1, "Until A's phone confirms it")
        try await b.sync()
        events = try await waiting(b)
        XCTAssertTrue(events.isEmpty)
        for phone in [b, a, b] { try await phone.sync() }
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        let answers = await mail.sends(to: b.id)
        XCTAssertEqual(answers.count, 2, "The photo and one answer")
    }

    func testFailedSaveTellsNobodyAndCanBeTriedAgain() async throws {
        let (a, b, message) = try await friends()
        let first = try await prepare(message, on: b)
        try await finish(first, on: b, succeeded: false)
        let state = try await b.state()
        XCTAssertEqual(state.pendingEvents?.isEmpty, true)
        for phone in [b, a] { try await phone.sync() }
        var told = try await rows(a)
        XCTAssertTrue(told.isEmpty)
        try await save(message, on: b)
        for phone in [b, a] { try await phone.sync() }
        told = try await rows(a)
        XCTAssertEqual(told.count, 1)
    }

    func testRestartDuringASaveSendsTheNotice() async throws {
        let (a, first, message) = try await friends()
        let notice = try await prepare(message, on: first)
        let b = try reopened(first)
        let restarted = try await waiting(b)
        XCTAssertEqual(restarted.count, 1)
        try await b.sync()
        // Too late to withdraw it.
        try await finish(notice, on: b, succeeded: false)
        let left = try await waiting(b)
        XCTAssertEqual(left.count, 1)
        try await a.sync()
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
    }

    func testSaveThatNeverReportsBackIsSentAfterAnHour() async throws {
        let (a, b, message) = try await friends()
        let start = Date()
        let notice = try await prepare(message, on: b, now: start)
        try await b.sync(now: start + 3_500)
        var sent = await mail.sends(to: a.id)
        XCTAssertTrue(sent.isEmpty)
        try await b.sync(now: start + 3_700)
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await finish(notice, on: b, succeeded: false, now: start + 3_710)
        let left = try await waiting(b)
        XCTAssertEqual(left.count, 1)
    }

    func testSavingAgainKeepsOneNotice() async throws {
        let (a, b, message) = try await friends()
        // A second save that fails can't take back the first one's notice.
        let notice = try await save(message, on: b)
        var again = try await prepare(message, on: b)
        XCTAssertEqual(again, notice)
        try await finish(again, on: b, succeeded: false)
        var events = try await waiting(b)
        XCTAssertEqual(events.count, 1)
        for phone in [b, a, b] { try await phone.sync() }
        events = try await waiting(b)
        XCTAssertTrue(events.isEmpty)
        // A knows. Nothing more is sent for this item.
        again = try await save(message, on: b)
        XCTAssertEqual(again, notice)
        for phone in [b, a] { try await phone.sync() }
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
    }

    func testTwoSavesAtOnceShareTheirNotice() async throws {
        let (_, b, message) = try await friends()
        let state = try await b.state(), id = try await item(b, message).id, now = ms(Date())
        for outcomes in [[true, false], [false, true], [false, false]] {
            var copy = state
            let first = try XCTUnwrap(copy.prepareSaveNotice(for: id, now: now))
            let second = try XCTUnwrap(copy.prepareSaveNotice(for: id, now: now))
            XCTAssertEqual(first, second)
            for succeeded in outcomes { copy.finishSave(first, succeeded: succeeded, now: now) }
            XCTAssertEqual(copy.pendingEvents?.count, outcomes.contains(true) ? 1 : 0, "\(outcomes)")
        }
    }

    func testLosingTheSavedItemDoesNotCancelTheNotice() async throws {
        for deleting in [true, false] {
            let (a, b, message) = try await friends()
            let notice = try await prepare(message, on: b)
            // The copy goes even before the save ends.
            try await lose(message, on: b, deleting: deleting)
            try await finish(notice, on: b)
            for phone in [b, a, b] { try await phone.sync() }
            let told = try await rows(a)
            XCTAssertEqual(told.count, 1)
            let left = try await waiting(b)
            XCTAssertTrue(left.isEmpty)
            try await tearDown()
        }
    }

    // MARK: The row

    func testRowIsUnreadMovesTheChatUpAndNamesOnlyTheMediaType() async throws {
        let (a, b, message) = try await friends()
        let before = try await a.state()
        XCTAssertEqual(ChatActivity(Array(before.history.values))?.unread, 0)
        try await Task.sleep(for: .milliseconds(20))
        try await save(message, on: b)
        for phone in [b, a] { try await phone.sync() }
        let state = try await a.state()
        let row = try XCTUnwrap(rows(state).first)
        XCTAssertEqual(row.conversation, .direct(b.id))
        XCTAssertEqual(row.author, b.id)
        XCTAssertTrue(row.isUnread && row.isNotice && row.inline)
        XCTAssertFalse(row.outgoing || row.canDelete || row.takesReactions || row.isUnopenedSnap)
        XCTAssertNil(row.deadline)
        XCTAssertNil(row.reference)
        XCTAssertEqual(state.saveSupport(for: row, at: Date()), .unavailable)
        XCTAssertGreaterThan(row.sent, try XCTUnwrap(ChatActivity(Array(before.history.values))).sent)
        let activity = try XCTUnwrap(ChatActivity(Array(state.history.values)))
        XCTAssertEqual(activity.label, "Saved your photo")
        XCTAssertEqual(activity.compactLabel, "Saved your photo")
        XCTAssertEqual(activity.sent, row.sent)
        XCTAssertEqual(activity.unread, 1)
        XCTAssertEqual(activity.snaps, 0)
        XCTAssertEqual(SavedKind.photo.notice(from: "Sam"), "Sam saved your photo")
        XCTAssertEqual(SavedKind.video.notice(from: "Sam"), "Sam saved your video")

        var video = row
        video = ChatItem(id: row.id, peer: row.peer, issuedAt: row.issuedAt, content: .savedNotice(.video), policy: nil,
                         temporaryExpiry: nil)
        XCTAssertEqual(ChatActivity([video])?.label, "Saved your video")
    }

    func testRowLeavesADayAfterItIsFirstSeen() async throws {
        let (a, b, message) = try await friends()
        try await save(message, on: b)
        for phone in [b, a] { try await phone.sync() }
        let unread = try await a.state(), shown = try XCTUnwrap(rows(unread).first).id
        let thread = try await a.vault.inspect { state, vault in
            VerifiedThread(for: .direct(b.id), state: state, vault: vault)
        }
        let viewer = Viewer(vault: a.vault)
        viewer.update(thread, deadline: nil)
        defer { viewer.setActive(false) }
        let marked = try await viewer.markSeen(shown, in: .direct(b.id))
        XCTAssertTrue(marked, "Showing the row is enough")
        var state = unread
        let row = try XCTUnwrap(rows(state).first), seen = Date() + 10 * day
        _ = state.sweepPhotos(at: seen)
        XCTAssertNotNil(state.history[row.id], "It waits to be seen")
        state.markSeen(row.id, at: seen)
        state.markSeen(row.id, at: seen + 60)
        let next = try XCTUnwrap(state.sweepPhotos(at: seen + day - 1))
        XCTAssertEqual(next, seen + day)
        XCTAssertNotNil(state.history[row.id])
        _ = state.sweepPhotos(at: seen + day)
        XCTAssertNil(state.history[row.id])
        XCTAssertTrue(state.receipts.keys.contains(.save(sender: b.id, message: message)), "It can't come back")
    }

    func testSenderIsToldAfterTheirOwnCopyIsGone() async throws {
        for isGroup in [false, true] {
            for deleting in [true, false] {
                let a: GroupPhone, b: GroupPhone, message: UUID
                if isGroup {
                    let all = try await phones()
                    (a, b) = (all[0], all[1])
                    message = try await share(from: a, to: club(all), with: [b, all[2]])
                } else {
                    (a, b, message) = try await friends()
                }
                try await lose(message, on: a, deleting: deleting)
                let kept = try await a.state()
                XCTAssertEqual(kept.sentRecords?.count, 1)
                XCTAssertTrue(kept.history.values.allSatisfy(\.isNotice))
                try await save(message, on: b)
                for phone in [b, a, b] { try await phone.sync() }
                let state = try await a.state()
                let told = rows(state)
                XCTAssertEqual(told.map(\.content), [.savedNotice(.photo)], "group \(isGroup), deleted \(deleting)")
                XCTAssertTrue(told.allSatisfy { state.canView($0) && $0.author == b.id })
                let left = try await waiting(b)
                XCTAssertTrue(left.isEmpty)
                try await tearDown()
            }
        }
    }

    func testSenderIsToldAboutAVideoThatIsGone() async throws {
        let (a, b, _) = try await friends()
        let start = try await a.state()
        for deleting in [true, false] {
            var state = start
            let id = UUID(), message = UUID()
            state.record(.video(retention: .saved, playback: .once, durationMS: 3_000), id: id, peer: b.id, issuedAt: ms(Date()),
                         outgoing: true, policy: .initial, message: message)
            if deleting { state.removeVideo(assetID: id) }
            else { _ = state.sweepPhotos(at: try XCTUnwrap(state.history[id]?.deadline)) }
            XCTAssertNil(state.history[id])
            try read(event(.saved(notice: UUID(), ItemReference(author: a.id, message: message), .video), from: b.id, to: a.id),
                     in: &state)
            XCTAssertEqual(rows(state).map(\.content), [.savedNotice(.video)], "deleted \(deleting)")
        }
    }

    func testInAGroupOnlyTheAuthorIsTold() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let message = try await share(from: c, to: roster, with: [a, b])
        let before = await mail.sends.count
        let notice = try await save(message, on: b)
        for phone in [b, a, c] { try await phone.sync() }
        let sent = await mail.sends.dropFirst(before)
        XCTAssertEqual(sent.map(\.recipient), [c.id.relayID, b.id.relayID])
        for phone in [a, b] {
            let told = try await rows(phone)
            XCTAssertTrue(told.isEmpty)
        }
        let state = try await c.state()
        let row = try XCTUnwrap(rows(state).first)
        XCTAssertEqual(row.conversation, .group(roster.id))
        XCTAssertEqual(row.group, GroupMessageContext(groupID: roster.id, revision: roster.revision, messageID: notice,
                                                      sender: try XCTUnwrap(roster.member(b.id)),
                                                      owner: try XCTUnwrap(roster.member(c.id))))
        XCTAssertTrue(state.canView(row) && row.isUnread)
        XCTAssertFalse(row.takesReactions)
        XCTAssertNil(state.item(ItemReference(author: b.id, message: notice), in: .group(roster.id)))
    }

    // MARK: Until it is confirmed

    func testUnconfirmedNoticeIsSentAgainEachDayWithTheSameID() async throws {
        let (a, b, message) = try await friends()
        let start = Date()
        let notice = try await save(message, on: b, now: start)
        try await b.sync(now: start)
        let first = try await waiting(b)
        XCTAssertEqual(first.count, 1)
        for wait in [15, 3_600, day - 60] { try await b.sync(now: start + wait) }
        var sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await b.sync(now: start + day + 60)
        try await b.sync(now: start + day + 75)
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent.map(\.deliveryID)).count, 2)
        XCTAssertEqual(Set(sent.map(\.packet)).count, 2)
        let second = try await waiting(b)
        XCTAssertEqual(second.map(\.kind), first.map(\.kind))
        guard case .saved(notice, _, _) = second.first?.kind else { return XCTFail("Same notice") }

        // A was away all that time. Its copy expires before the notice is read.
        let back = start + day + 90
        try await a.vault.transaction { _ = $0.sweepPhotos(at: back) }
        try await a.sync(now: back)
        let state = try await a.state()
        XCTAssertEqual(state.history.values.map(\.content), [.savedNotice(.photo)])
        try await b.sync(now: back + 10)
        let left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
        try await b.sync(now: start + 2 * day + 180)
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
    }

    func testEachDuplicateIsConfirmedAndMakesNoSecondRow() async throws {
        let (a, b, message) = try await friends()
        let start = Date()
        try await save(message, on: b, now: start)
        try await b.sync(now: start)
        // The first answer never reaches B.
        await mail.fail("reject")
        try await a.sync(now: start)
        try await b.sync(now: start + 10)
        var left = try await waiting(b)
        XCTAssertEqual(left.count, 1)
        // A reads the row, and it goes, before the next one arrives.
        try await a.vault.transaction { [day] state in
            let row = try XCTUnwrap(state.history.values.first(where: \.isUnread))
            state.markSeen(row.id, at: start + 20)
            _ = state.sweepPhotos(at: start + 20 + day)
            XCTAssertNil(state.history[row.id])
        }
        try await b.sync(now: start + day + 60)
        try await a.sync(now: start + day + 90)
        let told = try await rows(a)
        XCTAssertTrue(told.isEmpty)
        try await b.sync(now: start + day + 120)
        left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
        let sent = await mail.sends
        XCTAssertEqual(sent.count { $0.recipient == a.id.relayID }, 2)
        XCTAssertEqual(sent.count { $0.recipient == b.id.relayID }, 3, "The photo and two answers")
    }

    func testAttemptsEndAfterThirtyDaysAndNeverKeepTheSweepBusy() async throws {
        let (a, b, message) = try await friends()
        let start = Date()
        let notice = try await save(message, on: b, now: start)
        try await b.sync(now: start)
        var state = try await b.state()
        let account = try state.enrolled(), key = try XCTUnwrap(state.pendingEvents?.keys.first)
        var deliveries = Set<UUID>()
        var now = start
        while now < start + 30 * day - 60 {
            // The next look at the vault is always later than this one.
            let next = try XCTUnwrap(state.sweepPhotos(at: now))
            XCTAssertGreaterThan(next, now)
            XCTAssertLessThanOrEqual(next, now + day)
            XCTAssertEqual(state.pendingEvents?.count, 1)
            _ = try state.prepareEvent(key, account: account, ready: [], now: ms(now))
            state.finishDelivery(of: key)
            deliveries.insert(try XCTUnwrap(state.pendingEvents?[key]).deliveryID)
            now += day / 2
        }
        XCTAssertEqual(deliveries.count, 30)
        _ = state.sweepPhotos(at: start + 30 * day)
        XCTAssertEqual(state.pendingEvents?.isEmpty, true)
        // A may still not know, so another save tries again.
        let id = try await item(b, message).id
        XCTAssertNotEqual(try state.prepareSaveNotice(for: id, now: ms(start + 30 * day - 600)), notice)

        // An answer that can't be sent just ends. The next notice asks for another.
        var author = try await a.state()
        let saved = event(.saved(notice: notice, ItemReference(author: a.id, message: message), .photo), from: b.id, to: a.id)
        try read(saved, in: &author)
        XCTAssertEqual(author.pendingEvents?.count, 1)
        let end = try XCTUnwrap(author.pendingEvents?.values.first?.expiresAt)
        let expiry = Date(timeIntervalSince1970: Double(end) / 1000)
        XCTAssertGreaterThan(try XCTUnwrap(author.sweepPhotos(at: expiry)), expiry)
        XCTAssertEqual(author.pendingEvents?.isEmpty, true)
    }

    func testReceiptOutlastsEveryRepeat() async throws {
        let (a, b, message) = try await friends()
        var state = try await a.state()
        let saved = event(.saved(notice: UUID(), ItemReference(author: a.id, message: message), .photo), from: b.id, to: a.id)
        try read(saved, in: &state)
        let end = try XCTUnwrap(state.receipts[.save(sender: b.id, message: message)])
        XCTAssertGreaterThanOrEqual(end, saved.issuedAt + 31 * Snap.lifetimeMilliseconds)
        // Another notice for the same item, even with another ID, is not another row.
        try read(event(.saved(notice: UUID(), ItemReference(author: a.id, message: message), .photo), from: b.id, to: a.id),
                 in: &state)
        XCTAssertEqual(rows(state).count, 1)
    }

    // MARK: Delivery

    func testLostReplyRetriesTheSamePacket() async throws {
        let (a, b, message) = try await friends()
        try await save(message, on: b)
        await mail.fail("reply")
        do { try await b.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        try await b.sync()
        try await b.sync()
        let sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent.map(\.packet)).count, 1)
        try await a.sync()
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
    }

    func testRejectedNoticeWaitsForTheNextDay() async throws {
        let (a, b, message) = try await friends()
        let start = Date()
        try await save(message, on: b, now: start)
        await mail.fail("reject")
        try await b.sync(now: start)
        try await b.sync(now: start + 600)
        var sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 1)
        try await b.sync(now: start + day + 60)
        sent = await mail.sends(to: a.id)
        XCTAssertEqual(sent.count, 2)
        try await a.sync(now: start + day + 90)
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
    }

    private func talk(_ a: GroupPhone, _ b: GroupPhone, now: Date) async throws {
        for round in 1...10 {
            for (sender, recipient) in [(a, b), (b, a)] {
                _ = try await sender.exchange.sendText("\(round)", to: recipient.id, expectedPolicy: .initial)
                try await sender.sync(now: now)
                try await recipient.sync(now: now)
            }
        }
    }

    // A packet sealed before the wait would no longer open after this much conversation.
    func testRefusedNoticeAndAnswerAreStillReadableAfterAConversation() async throws {
        let (a, b, message) = try await friends()
        let start = Date()
        try await save(message, on: b, now: start)
        await mail.refuse(a.id)
        try await b.sync(now: start)
        try await talk(a, b, now: start)
        try await b.sync(now: start + 65)
        await mail.refuse(b.id)
        try await a.sync(now: start + 65)
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
        try await talk(a, b, now: start + 65)
        try await a.sync(now: start + 3_700)
        try await b.sync(now: start + 3_700)
        let left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
    }

    /// A's group roster can't be refreshed when the notice arrives, then the two keep talking.
    func testNoticeThatCannotBeJudgedYetIsHeldNotLeftSealed() async throws {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let roster = try await club(all)
        let message = try await share(from: a, to: roster, with: [b, all[2]])
        try await save(message, on: b)
        try await b.sync()
        let delivery = try await unwrap(mail.sends(to: a.id).last).deliveryID
        await mail.groups.fail("list")
        do { try await a.sync(); XCTFail("No roster") } catch URLError.timedOut {}
        var state = try await a.state()
        XCTAssertEqual(state.heldEvents?.count, 1)
        XCTAssertTrue(rows(state).isEmpty)
        var acks = await mail.acks
        XCTAssertEqual(acks.count { $0 == delivery }, 1)
        let held = state
        try await a.sync()
        state = try await a.state()
        XCTAssertEqual(state.heldEvents?.isEmpty, true)
        XCTAssertEqual(rows(state).count, 1)
        try await talk(a, b, now: Date())
        acks = await mail.acks
        XCTAssertEqual(acks.count { $0 == delivery }, 1)
        let left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)

        // One whose sender isn't in the group yet waits for the rest of the inbox, and no longer.
        for arriving in [nil, [b.id], []] as [Set<UUID>?] {
            var copy = held
            copy.groups[roster.id]?.roster = GroupAudience(id: roster.id, revision: roster.revision,
                                                           members: roster.members.filter { $0.id != b.id }, policy: roster.policy)
            copy.settleEvents(now: ms(Date()), ready: [roster.id], arriving: arriving)
            XCTAssertEqual(copy.heldEvents?.isEmpty, arriving == [])
            XCTAssertTrue(rows(copy).isEmpty)
        }
        var suspended = held
        suspended.suspend(b.id)
        suspended.pruneEvents(now: ms(Date()))
        XCTAssertEqual(suspended.heldEvents?.isEmpty, true)
    }

    /// What a relay can read of a request. Base64 can spell any short word by chance, so what is sealed is left out,
    /// and so are the public keys that a phone publishes.
    private func readable(_ request: Data) throws -> String {
        func strip(_ value: Any) -> Any {
            if let row = value as? [String: Any] {
                return row.filter { !["packet", "ciphertext", "keys", "lastResort"].contains($0.key) }.mapValues(strip)
            }
            return (value as? [Any])?.map(strip) ?? value
        }
        let rest = strip(try JSONSerialization.jsonObject(with: request))
        return String(decoding: try JSONSerialization.data(withJSONObject: rest), as: UTF8.self).lowercased()
    }

    func testRelaySeesOrdinaryDeliveries() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let group = try await share(from: a, to: roster, with: [b, c])
        let direct = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for phone in [a, b] { try await phone.sync() }
        let before = await mail.sends.count
        var notices: [UUID] = []
        for message in [group, direct] { notices.append(try await save(message, on: b)) }
        for phone in [b, a, b] { try await phone.sync() }
        var sends = await mail.sends.dropFirst(before)
        XCTAssertEqual(sends.count, 3, "One answer an hour for each person, whatever the chat")
        for phone in [a, b] { try await phone.sync(now: Date() + 3_700) }
        sends = await mail.sends.dropFirst(before)
        XCTAssertEqual(sends.count, 4)
        let left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
        let requests = await mail.requests
        var found = 0
        for request in requests {
            let text = String(decoding: request, as: UTF8.self).lowercased()
            for id in notices { XCTAssertFalse(text.contains(id.relayID)) }
            let open = try readable(request)
            for word in ["notice", "camera", "photo", "saved"] { XCTAssertFalse(open.contains(word), word) }
            guard let row = try JSONSerialization.jsonObject(with: request) as? [String: Any],
                  sends.contains(where: { $0.deliveryID == row["deliveryID"] as? String }), row["packet"] != nil else { continue }
            found += 1
            XCTAssertEqual(Set(row.keys), ["deliveryID", "recipient", "expiresAt", "kind", "packet"])
            for id in [group, direct, roster.id] { XCTAssertFalse(text.contains(id.relayID)) }
        }
        XCTAssertEqual(found, 4)
    }

    // MARK: Answers

    func testOneAnswerAnHourListsEveryNotice() async throws {
        let (a, b, first) = try await friends()
        var messages = [first]
        for _ in 0..<2 { messages.append(try await send(from: a, to: b)) }
        let start = Date()
        for message in messages { try await save(message, on: b, now: start) }
        let before = await mail.sends(to: b.id).count
        for phone in [b, a, b] { try await phone.sync(now: start) }
        var answers = await mail.sends(to: b.id).count - before
        XCTAssertEqual(answers, 1)
        let told = try await rows(a)
        XCTAssertEqual(told.count, 3)
        var left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)

        // The next ones wait for the hour to pass.
        for wait in [60.0, 1_800] {
            let message = try await send(from: a, to: b)
            try await save(message, on: b, now: start + wait)
            for phone in [b, a, b] { try await phone.sync(now: start + wait) }
        }
        answers = await mail.sends(to: b.id).count - before - 2
        XCTAssertEqual(answers, 1)
        left = try await waiting(b)
        XCTAssertEqual(left.count, 2)
        for phone in [a, b] { try await phone.sync(now: start + 3_700) }
        answers = await mail.sends(to: b.id).count - before - 2
        XCTAssertEqual(answers, 2)
        left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
    }

    func testRepeatedNoticesGetNoMoreAnswers() async throws {
        let (a, b, message) = try await friends()
        let start = Date(), reference = ItemReference(author: a.id, message: message)
        let notice = try await save(message, on: b, now: start)
        for phone in [b, a] { try await phone.sync(now: start) }
        let before = await mail.sends(to: b.id).count
        // A modified client repeats its notice, and invents others, for half a day.
        for hour in 1...12 {
            let now = start + Double(hour) * 3_700
            for id in [notice, UUID()] {
                try await deliver(event(.saved(notice: id, reference, .photo), from: b.id, to: a.id, issued: ms(now)),
                                  from: b, to: a)
            }
            try await a.sync(now: now)
        }
        var after = await mail.sends(to: b.id).count
        XCTAssertEqual(after, before)
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
        // An honest phone repeats it once a day, if the answer never arrived.
        let next = start + day + 60
        try await deliver(event(.saved(notice: notice, reference, .photo), from: b.id, to: a.id, issued: ms(next)), from: b, to: a)
        try await a.sync(now: next)
        after = await mail.sends(to: b.id).count
        XCTAssertEqual(after, before + 1)
    }

    func testAnswerListsAHundredNoticesAtMost() async throws {
        let (a, b, _) = try await friends()
        var state = try await a.state()
        let now = ms(Date())
        for _ in 0..<120 {
            let message = UUID()
            state.record(.video(retention: .saved, playback: .once, durationMS: 3_000), id: UUID(), peer: b.id, issuedAt: now,
                         outgoing: true, policy: .initial, message: message)
            try read(event(.saved(notice: UUID(), ItemReference(author: a.id, message: message), .video), from: b.id, to: a.id),
                     in: &state)
        }
        XCTAssertEqual(rows(state).count, 120)
        XCTAssertEqual(state.pendingEvents?.count, 1)
        let (key, pending) = try XCTUnwrap(state.pendingEvents?.first)
        guard case .savedConfirmed(let notices?) = pending.kind else { return XCTFail("An answer") }
        XCTAssertEqual(notices.count, 100)
        let envelope = try XCTUnwrap(state.prepareEvent(key, account: state.enrolled(), ready: [], now: now))
        XCTAssertLessThan(envelope.packet.count, 16_384)
    }

    func testAnswerWaitsUntilTheOtherPhoneIsKnownToHaveBuild7() async throws {
        let (a, b, message) = try await friends()
        try await save(message, on: b)
        try await b.sync()
        await mail.downgrade(b.id)
        try await a.vault.transaction { $0.build7Peers = nil }
        let before = await mail.sends(to: b.id).count
        try await a.sync()
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
        var after = await mail.sends(to: b.id).count
        XCTAssertEqual(after, before)
        await mail.upgrade(b.id)
        for phone in [a, a, b] { try await phone.sync() }
        after = await mail.sends(to: b.id).count
        XCTAssertEqual(after, before + 1)
        let left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
    }

    // Its day began when it was queued, and it may have waited for most of that.
    func testAnswerThatWaitedHasAWholeDayToArrive() async throws {
        let (a, b, first) = try await friends()
        let second = try await send(from: a, to: b), start = Date()
        try await save(first, on: b, now: start)
        for phone in [b, a, b] { try await phone.sync(now: start) }
        try await save(second, on: b, now: start + 60)
        for phone in [b, a] { try await phone.sync(now: start + 60) }
        let before = await mail.sends(to: b.id).count

        let late = start + day - 60
        await mail.fail("reply")
        do { try await a.sync(now: late); XCTFail("Lost reply") } catch URLError.timedOut {}
        // It may have arrived, so it can only be sent again as it was.
        try await a.sync(now: late + 7_200)
        let answers = await mail.sends(to: b.id).dropFirst(before)
        XCTAssertEqual(answers.count, 2)
        let answer = try XCTUnwrap(answers.first), again = try XCTUnwrap(answers.last)
        XCTAssertGreaterThanOrEqual(answer.expiresAt, ms(late) + Snap.lifetimeMilliseconds)
        XCTAssertEqual(again.expiresAt, answer.expiresAt)
        XCTAssertEqual(again.deliveryID, answer.deliveryID)
        XCTAssertEqual(again.packet, answer.packet)
        try await b.sync(now: late + 7_260)
        let left = try await waiting(b)
        XCTAssertTrue(left.isEmpty)
    }

    func testAnswerWithoutAReplyIsSentAgainUnchangedOrReplacedAfterAnHour() async throws {
        let (a, b, first) = try await friends()
        let second = try await send(from: a, to: b)
        try await save(first, on: b)
        try await b.sync()
        let before = await mail.sends(to: b.id).count
        await mail.fail("reply")
        do { try await a.sync(); XCTFail("Lost reply") } catch URLError.timedOut {}
        // It may have arrived. Another one now could be the second this hour.
        var state = try await a.state()
        let now = ms(Date()), account = try state.enrolled()
        try read(event(.saved(notice: UUID(), ItemReference(author: a.id, message: second), .photo), from: b.id, to: a.id),
                 in: &state)
        XCTAssertEqual(state.pendingEvents?.count, 1)
        let key = try XCTUnwrap(state.pendingEvents?.keys.first)
        XCTAssertNil(try state.prepareEvent(key, account: account, ready: [], now: now))
        XCTAssertNotNil(try state.prepareEvent(key, account: account, ready: [], now: now + 3_700_000))
        guard case .savedConfirmed(let notices?) = state.pendingEvents?[key]?.kind else { return XCTFail("An answer") }
        XCTAssertEqual(notices.count, 2)

        try await a.sync()
        let answers = await mail.sends(to: b.id).dropFirst(before)
        XCTAssertEqual(answers.count, 2)
        XCTAssertEqual(Set(answers.map(\.packet)).count, 1)
    }

    // MARK: What ends the attempts

    func testAttemptsEndWithTheFriendship() async throws {
        let (a, b, message) = try await friends()
        let id = try await item(b, message).id
        try await save(message, on: b)
        await mail.interceptSend { throw URLError(.notConnectedToInternet) }
        do { try await b.sync(); XCTFail("Offline") } catch URLError.notConnectedToInternet {}
        let state = try await b.state(), account = try state.enrolled(), now = ms(Date())
        let key = try XCTUnwrap(state.pendingEvents?.keys.first)
        XCTAssertNotNil(state.pendingEvents?[key]?.packet)

        var suspended = state
        suspended.suspend(a.id)
        var verifiedAgain = suspended
        verifiedAgain.records = state.records
        verifiedAgain.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
        var unfriended = state
        unfriended.contacts[a.id]?.remoteVerified = false
        var removed = state
        removed.contacts[a.id] = nil
        for var ended in [suspended, verifiedAgain, unfriended, removed] {
            XCTAssertNil(try ended.prepareEvent(key, account: account, ready: [], now: now))
            _ = ended.sweepPhotos(at: Date())
            XCTAssertEqual(ended.pendingEvents?.isEmpty, true)
            XCTAssertNil(ended.history[id]?.saveNotice)
        }
        var replaced = state
        replaced.account = Account(card: b.card, credential: Data([9]), pending: [])
        XCTAssertNil(replaced.pendingEvents)
        XCTAssertNil(replaced.sentRecords)
    }

    func testAttemptsEndWithTheGroupMembership() async throws {
        let all = try await phones()
        let (a, b) = (all[0], all[1])
        let roster = try await club(all)
        let message = try await share(from: a, to: roster, with: [b, all[2]])
        try await save(message, on: b)
        let state = try await b.state(), account = try state.enrolled(), now = ms(Date())
        let key = try XCTUnwrap(state.pendingEvents?.keys.first)
        func changed(_ members: [GroupMember]) -> LocalState {
            var copy = state
            copy.groups[roster.id]?.reconcile(GroupAudience(id: roster.id, revision: 2, members: members, policy: roster.policy))
            return copy
        }
        func returning(_ id: UUID) -> [GroupMember] {
            roster.members.map { $0.id == id ? GroupMember(card: $0.card, period: UUID(), startRevision: 2) : $0 }
        }
        var left = state
        left.groups[roster.id]?.archive()
        for var ended in [left, changed(roster.members.filter { $0.id != a.id }), changed(returning(a.id)), changed(returning(b.id))] {
            XCTAssertNil(try ended.prepareEvent(key, account: account, ready: [roster.id], now: now))
            ended.pruneEvents(now: now)
            XCTAssertEqual(ended.pendingEvents?.isEmpty, true)
        }
        // Someone else leaving, or an old roster, ends nothing.
        var smaller = changed(roster.members.filter { $0.id != all[2].id })
        XCTAssertNil(try smaller.prepareEvent(key, account: account, ready: [], now: now))
        smaller.pruneEvents(now: now)
        XCTAssertNotNil(try smaller.prepareEvent(key, account: account, ready: [roster.id], now: now))

        try await b.service.leave(roster.id)
        let before = await mail.sends.count
        try await b.sync()
        let after = await mail.sends.count
        XCTAssertEqual(after, before)
        let events = try await waiting(b)
        XCTAssertTrue(events.isEmpty)
    }

    // B told C while still a member. C hears about both in the same sync.
    func testSomeoneWhoLeavesAfterSavingIsStillNamed() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let message = try await share(from: c, to: roster, with: [a, b])
        try await lose(message, on: c, deleting: true)
        try await save(message, on: b)
        try await b.sync()
        try await b.service.leave(roster.id)
        let answers = await mail.sends(to: b.id).count
        try await c.sync()
        let state = try await c.state()
        XCTAssertNil(state.groups[roster.id]?.roster.member(b.id))
        let row = try XCTUnwrap(rows(state).first)
        XCTAssertEqual(row.author, b.id)
        XCTAssertTrue(state.canView(row))
        XCTAssertNotNil(GroupDetails(roster.id, state: state))
        XCTAssertTrue(state.pendingEvents?.isEmpty != false, "B has stopped waiting")
        let after = await mail.sends(to: b.id).count
        XCTAssertEqual(after, answers)
    }

    // C hears about B's notice, departure and return in one sync.
    func testSomeoneWhoLeavesAndReturnsAfterSavingIsStillNamed() async throws {
        for deleting in [true, false] {
            let all = try await phones()
            let (a, b, c) = (all[0], all[1], all[2])
            let roster = try await club(all)
            let message = try await share(from: c, to: roster, with: [a, b])
            if deleting { try await lose(message, on: c, deleting: true) }
            try await save(message, on: b)
            try await b.sync()
            try await b.service.leave(roster.id)
            try await a.sync()
            try await a.service.replace(a.state().roster(for: roster.id), peers: [b.id, c.id])
            let answers = await mail.sends(to: b.id).count
            try await c.sync()
            let state = try await c.state()
            XCTAssertGreaterThan(try XCTUnwrap(state.groups[roster.id]?.roster.member(b.id)).startRevision, roster.revision)
            let row = try XCTUnwrap(rows(state).first, "deleted \(deleting)")
            XCTAssertEqual(row.author, b.id)
            XCTAssertTrue(state.canView(row))
            XCTAssertTrue(state.pendingEvents?.isEmpty != false, "Leaving ended B's wait")
            let after = await mail.sends(to: b.id).count
            XCTAssertEqual(after, answers)
            try await tearDown()
        }
    }

    // MARK: False notices

    func testFalseNoticesChangeNothing() async throws {
        let (a, b, message) = try await friends()
        let once = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .once)
        let text = try await a.exchange.sendText("Hello", to: b.id, expectedPolicy: .initial)
        let theirs = try await b.exchange.send(photo(), to: a.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        for phone in [a, b, a] { try await phone.sync() }
        let before = try await a.state(), notice = UUID()
        func claim(_ message: UUID, author: UUID? = nil, _ kind: SavedKind = .photo) -> ChatEvent.Kind {
            .saved(notice: notice, ItemReference(author: author ?? a.id, message: message), kind)
        }
        let claims = [event(claim(UUID()), from: b.id, to: a.id), event(claim(once), from: b.id, to: a.id),
                      event(claim(text), from: b.id, to: a.id), event(claim(message, .video), from: b.id, to: a.id),
                      event(claim(message, author: b.id), from: b.id, to: a.id), event(claim(theirs, author: b.id), from: b.id, to: a.id),
                      event(claim(theirs), from: b.id, to: a.id), event(claim(message), from: b.id, to: a.id, group: UUID()),
                      event(claim(message), from: UUID(), to: a.id), event(claim(message), from: b.id, to: UUID()),
                      event(claim(message), from: b.id, to: a.id, issued: ms(Date()) + 600_000),
                      event(.savedConfirmed(notices: [UUID()]), from: b.id, to: a.id)]
        let sent = await mail.sends(to: b.id).count
        for claim in claims {
            try await deliver(claim, from: b, to: a)
            try await a.sync()
            let after = try await a.state()
            XCTAssertEqual(after.history, before.history, "\(claim)")
            XCTAssertTrue(after.heldEvents?.isEmpty != false && after.pendingEvents?.isEmpty != false, "\(claim)")
            let acks = await mail.acks
            XCTAssertTrue(acks.contains(claim.deliveryID.relayID), "\(claim)")
        }
        let answers = await mail.sends(to: b.id).count
        XCTAssertEqual(answers, sent)
        // The real one still counts.
        try await save(message, on: b)
        for phone in [b, a] { try await phone.sync() }
        let told = try await rows(a)
        XCTAssertEqual(told.count, 1)
    }

    func testOnlySomeoneWhoReceivedItCanSaySo() async throws {
        let all = try await phones()
        let (a, b, c, d) = (all[0], all[1], all[2], all[3])
        let roster = try await club(all)
        let direct = try await a.exchange.send(photo(), to: b.id, seconds: nil, retention: .saved, expectedPolicy: .initial)
        let group = try await share(from: a, to: roster, with: [b, c])
        // D joins, C leaves and returns, and B stays.
        let members = [try XCTUnwrap(roster.member(a.id)), try XCTUnwrap(roster.member(b.id)),
                       GroupMember(card: c.card, period: UUID(), startRevision: 2),
                       GroupMember(card: d.card, period: UUID(), startRevision: 2)]
        let changed = GroupAudience(id: roster.id, revision: 2, members: members, policy: roster.policy)
        for gone in [false, true] {
            if gone { for message in [direct, group] { try await remove(message, on: a) } }
            var state = try await a.state()
            state.groups[roster.id]?.reconcile(changed)
            func told(_ peer: GroupPhone, _ message: UUID, in group: UUID?, answers: Int? = nil) throws -> Int {
                var copy = state
                try read(event(.saved(notice: UUID(), ItemReference(author: a.id, message: message), .photo),
                               from: peer.id, to: a.id, group: group), in: &copy, ready: [roster.id])
                copy.settleEvents(now: ms(Date()), ready: [roster.id], arriving: [])
                XCTAssertTrue(copy.heldEvents?.isEmpty != false)
                XCTAssertEqual(copy.pendingEvents?.count ?? 0, answers ?? rows(copy).count, "Only a notice that counts gets an answer")
                return rows(copy).count
            }
            for (peer, expected) in [(b, 1), (c, 0), (d, 0)] {
                XCTAssertEqual(try told(peer, group, in: nil), 0)
                XCTAssertEqual(try told(peer, direct, in: nil), expected)
                XCTAssertEqual(try told(peer, direct, in: roster.id), 0)
            }
            XCTAssertEqual(try told(b, group, in: roster.id), 1)
            XCTAssertEqual(try told(d, group, in: roster.id), 0)
            // C may have saved it before leaving, for as long as a message from then could still arrive.
            XCTAssertEqual(try told(c, group, in: roster.id, answers: 0), 1)
            let previous = state.groups[roster.id]?.previous ?? []
            state.groups[roster.id]?.previous = previous.map { PreviousRoster(roster: $0.roster, proofs: $0.proofs, expiresAt: .distantPast) }
            XCTAssertEqual(try told(c, group, in: roster.id), 0)
            // Someone removed before the photo was sent never had it, though their archived membership is recent.
            let later = GroupAudience(id: roster.id, revision: 3, members: members.filter { $0.id != b.id }, policy: roster.policy)
            state.groups[roster.id]?.reconcile(later)
            XCTAssertEqual(try told(b, group, in: roster.id, answers: 0), 1)
            let next = UUID()
            state.recordGroup(.photo(retention: .saved, seconds: nil),
                              context: GroupMessageContext(groupID: roster.id, revision: 3, messageID: next, sender: members[0],
                                                           owner: members[0]),
                              id: next, issuedAt: ms(Date()), policy: .initial,
                              progress: GroupProgress(recipients: [c.id: .sent, d.id: .sent]))
            XCTAssertEqual(try told(b, next, in: roster.id), 0)
            XCTAssertEqual(try told(d, next, in: roster.id), 1)
        }
    }

    private func remove(_ message: UUID, on phone: GroupPhone) async throws {
        let id = try await item(phone, message).id
        try await phone.vault.transaction { $0.removePhoto(assetID: id) }
    }

    func testOnlyTheSenderOfTheItemCanConfirm() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let message = try await share(from: a, to: roster, with: [b, c])
        let notice = try await save(message, on: b)
        try await b.sync()
        let state = try await b.state()
        for (peer, group, expected) in [(c, roster.id, 1), (a, nil, 1), (a, UUID(), 1), (a, roster.id, 0)] as [(GroupPhone, UUID?, Int)] {
            var copy = state
            try read(event(.savedConfirmed(notices: [UUID(), notice]), from: peer.id, to: b.id, group: group), in: &copy)
            XCTAssertEqual(copy.pendingEvents?.count, expected)
        }
    }

    // The sender chooses the times inside an event. Only the relay's own can say how long to remember it.
    func testRejectedEventIsRememberedForAsLongAsTheRelayHasIt() async throws {
        let (a, b, message) = try await friends()
        let before = try await a.state(), expiry = ms(Date()) + Snap.lifetimeMilliseconds
        for end in [Int64.max, expiry - 2 * Snap.lifetimeMilliseconds, 0] {
            for kind in [.saved(notice: UUID(), ItemReference(author: a.id, message: message), .photo),
                         .savedConfirmed(notices: [UUID()])] as [ChatEvent.Kind] {
                let claim = ChatEvent(deliveryID: UUID(), issuedAt: end - Snap.lifetimeMilliseconds, expiresAt: end,
                                      sender: b.id, recipient: a.id, groupID: nil, kind: kind)
                try await deliver(claim, from: b, to: a, expiry: expiry)
                await mail.groups.fail("ack")
                do { try await a.sync(); XCTFail("Lost acknowledgement") } catch URLError.timedOut {}
                var state = try await a.state()
                XCTAssertEqual(state.receipts[.delivery(sender: b.id, id: claim.deliveryID)], expiry, "\(end)")
                XCTAssertEqual(state.history, before.history)
                // It isn't opened again, which would fail.
                try await a.sync()
                let acks = await mail.acks
                XCTAssertEqual(acks.count { $0 == claim.deliveryID.relayID }, 2)
                _ = state.sweepPhotos(at: Date(timeIntervalSince1970: Double(expiry) / 1000))
                XCTAssertNil(state.receipts[.delivery(sender: b.id, id: claim.deliveryID)])
            }
        }
    }

    // MARK: What the sender keeps

    func testWhatRemainsOfASentPhotoIsNotItsContent() async throws {
        let (a, b, message) = try await friends()
        for retention in [Retention.once, .replay] {
            _ = try await a.exchange.send(self.photo(), to: b.id, seconds: nil, retention: retention)
        }
        var state = try await a.state()
        let photo = try await item(a, message)
        _ = state.sweepPhotos(at: try XCTUnwrap(photo.deadline))
        XCTAssertEqual(state.sentRecords.map { Array($0.keys) }, [message], "Only what someone can save")
        let bytes = String(decoding: try JSONEncoder().encode(XCTUnwrap(state.sentRecords?[message])), as: UTF8.self)
        for word in ["key", "digest", "attachment", "policy"] { XCTAssertFalse(bytes.lowercased().contains(word), bytes) }

        var stranger = try await a.state()
        stranger.contacts[b.id] = nil
        stranger.removePhoto(assetID: photo.id)
        XCTAssertNil(stranger.sentRecords, "There is nobody left to tell us")
        // Nobody could be believed about it after this.
        state.suspend(b.id)
        XCTAssertEqual(remembered(state, at: Date()), 0)
    }

    // The usual order: this phone's copy goes when Mirage opens, just before the receipt is read.
    func testOpenReceiptEndsTheRecordOfAnItemThatIsGone() async throws {
        for isGroup in [false, true] {
            for deleting in [true, false] {
                let all = try await phones()
                let a = all[0], others = isGroup ? [all[1], all[2]] : [all[1]]
                let message: UUID
                if isGroup { message = try await share(from: a, to: club(all), with: others) }
                else { message = try await send(from: a, to: all[1]) }
                try await lose(message, on: a, deleting: deleting)
                for phone in others {
                    let state = try await a.state()
                    XCTAssertEqual(remembered(state, at: Date() + 33 * day), 1, "Someone may still open it")
                    try await open(message, on: phone)
                    try await a.sync()
                }
                // Their copies last a day. A save then is repeated for 30 days, and the last notice may take one more.
                let state = try await a.state()
                XCTAssertEqual(remembered(state, at: Date() + 32 * day), 1)
                XCTAssertEqual(remembered(state, at: Date() + 33 * day), 0, "group \(isGroup), deleted \(deleting)")
                try await tearDown()
            }
        }
    }

    func testNoticeEndsTheRecordLikeAnOpenReceipt() async throws {
        for isGone in [true, false] {
            let (a, b, message) = try await friends()
            if isGone { try await lose(message, on: a, deleting: true) }
            // From the menu, without opening it.
            try await save(message, on: b)
            for phone in [b, a, b] { try await phone.sync() }
            if !isGone { try await lose(message, on: a, deleting: true) }
            let state = try await a.state()
            XCTAssertEqual(rows(state).count, 1)
            XCTAssertEqual(remembered(state, at: Date() + 31 * day), 1, "It may be repeated")
            XCTAssertEqual(remembered(state, at: Date() + 33 * day), 0, "gone \(isGone)")
            try await tearDown()
        }
    }

    func testRecordEndsWhenNobodyIsLeft() async throws {
        let all = try await phones()
        let (a, b, c) = (all[0], all[1], all[2])
        let roster = try await club(all)
        let message = try await share(from: a, to: roster, with: [b, c])
        try await lose(message, on: a, deleting: true)
        let state = try await a.state(), soon = Date() + 3_600, later = Date() + 2 * day
        func changed(_ members: [GroupMember?]) -> LocalState {
            var copy = state
            copy.groups[roster.id]?.reconcile(GroupAudience(id: roster.id, revision: 2, members: members.compactMap { $0 },
                                                            policy: roster.policy))
            return copy
        }
        let me = roster.member(a.id), returned = GroupMember(card: c.card, period: UUID(), startRevision: 2)
        let gone = changed([me, returned])
        XCTAssertEqual(remembered(gone, at: soon), 1, "What they sent before they left can still arrive")
        XCTAssertEqual(remembered(gone, at: later), 0)
        var smaller = changed([me, roster.member(c.id)])
        XCTAssertEqual(remembered(smaller, at: later), 1)
        smaller.suspend(c.id)
        XCTAssertEqual(remembered(smaller, at: later), 0, "C's identity changed")
        var left = state
        left.groups[roster.id]?.archive()
        XCTAssertEqual(remembered(left, at: later), 0)
    }

    // An unopened copy never expires, so both phones count from when the item was sent.
    func testSomeoneWhoNeverOpensItIsForgottenOnlyOnceTheyCannotSaveIt() async throws {
        let (a, b, message) = try await friends()
        let copy = try await item(b, message), sent = copy.sent
        try await lose(message, on: a, deleting: true)
        var author = try await a.state(), saver = try await b.state()
        XCTAssertEqual(saver.saveSupport(for: copy, at: sent + 30 * day - 1), .ready)
        XCTAssertEqual(saver.saveSupport(for: copy, at: sent + 30 * day + 1), .openedTooLate)
        var late = try saver.without(["takesSaveNotices"])
        late.markSeen(copy.id, at: sent + 30 * day + 1)
        let first = try XCTUnwrap(late.history[copy.id])
        XCTAssertEqual(late.saveSupport(for: first, at: sent + 30 * day + 2), .openedTooLate, "An update wouldn't help")
        XCTAssertEqual(late.saveSupport(for: first, at: sent + 32 * day), .unavailable, "Its timer has ended")
        XCTAssertThrowsError(try late.prepareSaveNotice(for: copy.id, now: ms(sent + 30 * day + 2)))
        // Opened in time, it can be saved for as long as it lasts, and that save repeated for 30 days.
        saver.markSeen(copy.id, at: sent + 30 * day - 1)
        let opened = try XCTUnwrap(saver.history[copy.id])
        XCTAssertEqual(saver.saveSupport(for: opened, at: sent + 31 * day - 2), .ready)
        XCTAssertEqual(remembered(author, at: sent + 62 * day), 1)
        XCTAssertEqual(remembered(author, at: sent + 63 * day), 0)

        // With No deletion both copies stay until someone deletes them, and so does what can be said about them.
        let never = ChatPolicy(duration: .never, revision: 1, author: a.id), id = UUID(), kept = UUID(), now = ms(Date())
        for isAuthor in [true, false] {
            var state = isAuthor ? author : saver
            let snap = try Snap(senderID: a.id, recipientID: b.id, issuedAt: now, digest: Data(count: 32), key: Data(count: 32),
                                seconds: nil, retention: .saved, messageID: kept, policy: never)
            state.recordPhoto(StoredPhoto(snap: snap, assetID: id), outgoing: isAuthor)
            if isAuthor { author = state } else { saver = state }
        }
        XCTAssertEqual(saver.saveSupport(for: try XCTUnwrap(saver.history[id]), at: sent + 1_000 * day), .ready)
        author.removePhoto(assetID: id)
        XCTAssertEqual(remembered(author, at: sent + 1_000 * day), 1)
        try read(event(.saved(notice: UUID(), ItemReference(author: a.id, message: kept), .photo), from: b.id, to: a.id), in: &author)
        XCTAssertEqual(remembered(author, at: sent + 1_000 * day), 0, "This phone has been told")
    }

    // MARK: Older vaults

    func testEarlierVaultsStillOpenAndTakePart() async throws {
        let (a, b, message) = try await friends()
        let id = try await item(b, message).id, reference = ItemReference(author: a.id, message: message), now = ms(Date())
        // An earlier Build 7 commit, with a reaction waiting.
        var saver = try await b.state()
        try saver.react("👍", to: id, now: now)
        saver = try saver.without(["sentRecords", "saveNotice", "membership", "save", "delivered"])
        XCTAssertEqual(saver.pendingEvents?.count, 1)
        let notice = try XCTUnwrap(saver.prepareSaveNotice(for: id, now: now))
        XCTAssertEqual(saver.pendingEvents?.count, 2)
        XCTAssertEqual(try saver.without([]).history[id]?.saveNotice, notice)

        // Build 6 kept a direct photo's message ID only in its send record.
        var author = try await a.state()
        author.pendingEvents = nil
        author = try author.without(["sentRecords", "directMessage", "directGeneration", "reactions", "build7Peers",
                                     "takesSaveNotices"])
        let old = try XCTUnwrap(author.history.values.first)
        XCTAssertNil(old.reference)
        for gone in [false, true] {
            var copy = author
            if gone { copy.removePhoto(assetID: old.id) }
            try read(event(.saved(notice: UUID(), reference, .video), from: b.id, to: a.id), in: &copy)
            XCTAssertTrue(rows(copy).isEmpty)
            try read(event(.saved(notice: notice, reference, .photo), from: b.id, to: a.id), in: &copy)
            XCTAssertEqual(rows(copy).count, 1, "gone \(gone)")
            XCTAssertEqual(copy.pendingEvents?.count, 1)
        }
    }

    /// Ones kept what they sent under another name, and answered each notice on its own.
    func testVaultFromTheFirstSaveNoticesStillOpens() async throws {
        struct Record: Codable { let thread: ConversationID; let kind: SavedKind; let generation: UUID }
        let (a, b, message) = try await friends()
        try await save(message, on: b)
        try await b.sync()
        await mail.interceptSend { throw URLError(.notConnectedToInternet) }
        do { try await a.sync(); XCTFail("Offline") } catch URLError.notConnectedToInternet {}
        let state = try await a.state()
        func list(_ value: some Encodable) throws -> Any {
            try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(value), format: nil)
        }
        func older(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(older) }
            guard let fields = value as? [String: Any] else { return value }
            return fields.reduce(into: [String: Any]()) {
                $0[$1.key] = $1.key == "savedConfirmed" ? ["notice": UUID().uuidString] : older($1.value)
            }
        }
        var fields = try XCTUnwrap(older(list(state)) as? [String: Any])
        fields["pastMedia"] = try list([UUID(): Record(thread: .direct(b.id), kind: .photo, generation: UUID())])
        var opened = try PropertyListDecoder().decode(LocalState.self, from:
            PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0))
        XCTAssertEqual(opened.pendingEvents?.count, 1)
        XCTAssertEqual(opened.history, state.history)
        // B repeats the notice tomorrow, and gets an answer it can read.
        opened.pruneEvents(now: ms(Date()))
        XCTAssertEqual(opened.pendingEvents?.isEmpty, true)
    }
}
