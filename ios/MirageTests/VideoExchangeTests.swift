import Foundation
import SignalKit
import XCTest
@testable import Mirage

// Real Signal sessions and vaults. Only the relay is replaced.
private actor VideoMailbox {
    typealias Object = [String: Any]
    let groups = GroupMailbox()
    private var upload = UUID().relayID
    private var open = Set<String>()
    private var admitted = Set<String>()
    private var delivered: [String: [Int: Data]] = [:]
    private var unavailable = Set<String>()
    private(set) var cancellations: [String] = []
    private var messages: [String: Object] = [:]
    private var parts: [Int: Data] = [:]
    private var faults: Set<String> = []
    private var onSupport: (@Sendable () async throws -> Void)?
    private var onRead: (@Sendable () async throws -> Void)?
    private var onStatus: (@Sendable () async throws -> Void)?
    private(set) var reservation: Data?
    private(set) var uploaded: [Int] = []
    private(set) var commits: [Data] = []
    private(set) var reads: [Int] = []
    private(set) var acks: [String] = []
    private(set) var fetches = 0
    private(set) var advertised = Set<String>()

    func fail(_ fault: String) { faults.insert(fault) }
    func interceptSupport(_ action: @escaping @Sendable () async throws -> Void) { onSupport = action }
    func interceptRead(_ action: @escaping @Sendable () async throws -> Void) { onRead = action }
    func interceptStatus(_ action: @escaping @Sendable () async throws -> Void) { onStatus = action }

    func redeliver(_ envelope: Envelope) throws {
        delivered[envelope.deliveryID] = parts
        messages[envelope.deliveryID] = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? Object)
    }

    func closeOnFetch() throws -> String {
        let id = try XCTUnwrap(messages.keys.first)
        faults.insert("closed:" + id)
        return id
    }

    func damageFirstDelivery(missing: Bool) throws -> String {
        let id = try XCTUnwrap(messages.keys.first)
        if missing {
            unavailable.insert(id)
        } else {
            var manifest = try XCTUnwrap(messages[id]?["videoManifest"] as? Object)
            let wrong = UUID().relayID
            manifest["attachmentID"] = wrong
            messages[id]?["attachmentID"] = wrong
            messages[id]?["videoManifest"] = manifest
        }
        return id
    }

    func respond(_ request: URLRequest) async throws -> (Int, Data) {
        if faults.contains("offline") { throw URLError(.notConnectedToInternet) }
        let data = try XCTUnwrap(request.httpBody)
        let sender = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.url?.query)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        let route = request.url?.lastPathComponent
        if route == "video-part" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(data.count))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mirage-Upload"), upload)
            let index = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Part").flatMap(Int.init))
            uploaded.append(index)
            if faults.remove("rejectPart") != nil { return (409, Data()) }
            parts[index] = data
            if faults.remove("part") != nil { throw URLError(.timedOut) }
            return (204, Data())
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        let id = body["deliveryID"] as? String
        func json(_ value: Any) throws -> (Int, Data) { (200, try JSONSerialization.data(withJSONObject: value)) }
        switch route {
        case "video-capability":
            XCTAssertEqual(body["version"] as? Int, 1)
            let ids = try XCTUnwrap(body["ids"] as? [String])
            if ids.isEmpty { advertised.insert(sender) }
            else {
                let action = onSupport
                onSupport = nil
                try await action?()
            }
            return try json(["supported": faults.remove("legacy") == nil ? ids : Array(ids.dropLast())])
        case "video-reserve", "video-status":
            if route == "video-reserve" {
                if reservation != data {
                    guard open.count < 2 else { return (429, Data()) }
                    upload = UUID().relayID
                    open.insert(upload)
                    parts = [:]
                    reservation = data
                }
            } else {
                XCTAssertEqual(body["uploadID"] as? String, upload)
                let action = onStatus
                onStatus = nil
                try await action?()
            }
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reservation)) as? Object)
            let expires = try XCTUnwrap((request["batch"] as? Object ?? request)["expiresAt"] as? Int64)
            let manifest = try XCTUnwrap(request["manifest"] as? Object)
            let all = try XCTUnwrap(manifest["parts"] as? [Object])
            let missing = all.indices.filter { parts[$0] == nil }
            return try json(["uploadID": upload, "deadline": expires - 120_000, "missing": missing])
        case "video-commit":
            commits.append(data)
            if faults.remove("stale") != nil { return (409, Data()) }
            if faults.remove("quota") != nil { return (429, Data()) }
            XCTAssertEqual(body["uploadID"] as? String, upload)
            open.remove(upload)
            admitted.insert(upload)
            let deliveries = try XCTUnwrap(body["deliveries"] as? [Object])
            var results: [Object] = []
            for (index, var delivery) in deliveries.enumerated() {
                let key = try XCTUnwrap(delivery["deliveryID"] as? String)
                let recipient = try XCTUnwrap(delivery["recipient"] as? String)
                let delayed = (index == 1 && faults.remove("partial") != nil)
                    || faults.remove("partial-" + recipient) != nil
                results.append(["deliveryID": key, "status": delayed ? 429 : 204])
                guard !delayed, !acks.contains(key) else { continue }
                delivery["sender"] = sender
                delivery["expiresAt"] = try XCTUnwrap(delivery["expiresAt"] as? Int64) - 120_000
                if var receipt = body["batch"] as? Object {
                    let entries = try XCTUnwrap(receipt.removeValue(forKey: "entries") as? [Object])
                    XCTAssertEqual(entries[index]["deliveryID"] as? String, key)
                    receipt.merge(entries[index]) { _, value in value }
                    delivery["group"] = receipt
                }
                messages[key] = delivery
                delivered[key] = parts
            }
            if faults.remove("commit") != nil { throw URLError(.timedOut) }
            return try json(["results": results])
        case "send":
            if faults.remove("beforeStore") != nil { throw URLError(.timedOut) }
            if faults.remove("rejectControl") != nil { return (409, Data()) }
            var message = body
            message["sender"] = sender
            messages[try XCTUnwrap(id)] = message
        case "list":
            let entries = messages.values.filter { $0["recipient"] as? String == sender }.map {
                var row = $0.filter { ["deliveryID", "sender", "expiresAt"].contains($0.key) }
                row["hasAttachment"] = $0["attachmentID"] != nil || $0["videoManifest"] != nil
                return row
            }
            return try json(["entries": entries])
        case "fetch":
            fetches += 1
            if faults.remove("fetch") != nil { return (503, Data()) }
            if let id, faults.remove("closed:" + id) != nil {
                messages[id] = nil
                return (404, Data())
            }
            var message = try XCTUnwrap(messages[try XCTUnwrap(id)])
            if faults.remove("swap") != nil {
                var manifest = try XCTUnwrap(message["videoManifest"] as? Object)
                let other = UUID().relayID
                manifest["attachmentID"] = other
                message["attachmentID"] = other
                message["videoManifest"] = manifest
            }
            if faults.contains("period") {
                var group = try XCTUnwrap(message["group"] as? Object)
                var owner = try XCTUnwrap(group["recipient"] as? Object)
                owner["period"] = UUID().relayID
                group["recipient"] = owner
                message["group"] = group
            }
            return try json(message)
        case "video-read":
            let index = try XCTUnwrap(body["index"] as? Int)
            reads.append(index)
            let key = try XCTUnwrap(id)
            if unavailable.contains(key) { return (404, Data()) }
            let action = onRead
            onRead = nil
            try await action?()
            var bytes = try XCTUnwrap(delivered[key]?[index])
            if faults.remove("corrupt") != nil { bytes[0] ^= 1 }
            if faults.remove("delay") != nil { throw URLError(.timedOut) }
            return (200, bytes)
        case "ack":
            let key = try XCTUnwrap(id)
            if faults.remove("ack") != nil { throw URLError(.timedOut) }
            acks.append(key)
            messages[key] = nil
        case "video-cancel":
            let id = try XCTUnwrap(body["uploadID"] as? String)
            cancellations.append(id)
            if admitted.contains(id) { return (409, Data()) }
            if faults.remove("cancel") != nil { throw URLError(.timedOut) }
            open.remove(id)
            if faults.remove("cancelReply") != nil { throw URLError(.timedOut) }
        default: return try await groups.respond(request)
        }
        return (204, Data())
    }
}

@MainActor
final class VideoExchangeTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = VideoMailbox()
    private let draft = VideoMetadata(quality: .hd60, durationMS: 2_345, hasAudio: true)

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: id.uuidString))
        }
    }

    private func connected(_ phone: GroupPhone) throws -> GroupPhone {
        let relay = try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) }
        return GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault, relay: relay)
    }

    private func setup() async throws -> (GroupPhone, GroupPhone, GroupPhone) {
        let (a, b, c, _) = try await mail.groups.phones(namespaces)
        return try (connected(a), connected(b), connected(c))
    }

    private func seal(_ phone: GroupPhone, twoParts: Bool = false) throws -> SealedVideo {
        let files = try phone.vault.videoFiles
        let bytes = Data(repeating: 7, count: twoParts ? 4_194_277 : 29)
        let url = try files.newRecording(reserving: bytes.count)
        try bytes.write(to: url, options: .completeFileProtection)
        return try files.sealRecording(file: url, id: UUID())
    }

    private func send(_ a: GroupPhone, to b: GroupPhone, twoParts: Bool = false) async throws -> SealedVideo {
        let clip = try seal(a, twoParts: twoParts)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .loop,
                                           retention: .replay, expectedPolicy: nil, audience: nil)
        return clip
    }

    private func drain(_ phone: GroupPhone, now: Date = Date()) async throws {
        for _ in 0..<8 {
            if try await !phone.exchange.sync(now: now) { return }
        }
        XCTFail("Retry loop failed to yield")
    }

    // Complete a real link decision, then lose its acknowledgement before storage.
    private func pendingReceipt(issuer: GroupPhone, requester: GroupPhone,
                                compared: Bool = false) async throws -> FriendDelivery {
        let owner = Pairing(vault: issuer.vault, relay: issuer.relay)
        let guest = Pairing(vault: requester.vault, relay: requester.relay)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let url = try await owner.issueLink(now: now)
        try await guest.request(guest.previewLink(url, now: now), name: "River")
        try await requester.sync()
        try await issuer.sync()
        let review = try await issuer.state().pendingFriendRequests?.values.first?.reviewID
        try await owner.decide(XCTUnwrap(review), approve: true)
        try await issuer.sync()
        await mail.fail("beforeStore")
        do { try await requester.sync(); XCTFail("Expected lost receipt") } catch URLError.timedOut {}
        let pending = try await requester.state()
        XCTAssertTrue(pending.awaitsFriendConfirmation(issuer.id))
        XCTAssertEqual(pending.contacts[issuer.id]?.comparedLocally, compared)
        return try XCTUnwrap(pending.friendOutbox.values.first)
    }

    func testVideoWaitsForLinkReceiptBeforeReservationAndResumesWithoutComparison() async throws {
        let (_, issuer, requester) = try await setup()
        _ = try await pendingReceipt(issuer: issuer, requester: requester)
        let clip = try await send(requester, to: issuer)
        await mail.fail("beforeStore")
        do { try await requester.sync(); XCTFail("Expected lost retry") } catch URLError.timedOut {}
        let more = try await VideoTransfer(vault: requester.vault, relay: requester.relay).step(now: Date())
        XCTAssertFalse(more, "Held work must not spin")
        let reserved = await mail.reservation
        XCTAssertNil(reserved)
        let queued = try await requester.state()
        XCTAssertEqual(queued.history[clip.assetID]?.status, .queued)
        XCTAssertNil(queued.videoOutbox[clip.assetID]?.uploadID)
        try await drain(requester)
        try await drain(issuer)
        let received = try await issuer.state()
        XCTAssertEqual(received.contacts[requester.id]?.connectedByLink, true)
        XCTAssertEqual(received.contacts[requester.id]?.comparedLocally, false)
        XCTAssertEqual(received.videos.values.first?.key, clip.key)
    }

    func testNewPendingReceiptDuringStatusHoldsCommitWithoutLosingReservation() async throws {
        let (_, issuer, requester) = try await setup()
        let receipt = try await pendingReceipt(issuer: issuer, requester: requester)
        let clip = try await send(requester, to: issuer)
        try await requester.sync()
        let started = try await requester.state()
        let upload = try XCTUnwrap(started.videoOutbox[clip.assetID]?.uploadID)
        await mail.interceptStatus {
            try await requester.vault.transaction { $0.friendOutbox[receipt.deliveryID] = receipt }
        }
        let more = try await requester.exchange.sync(now: Date())
        XCTAssertFalse(more)
        let held = try await requester.state()
        XCTAssertEqual(held.videoOutbox[clip.assetID]?.uploadID, upload)
        XCTAssertEqual(held.videoOutbox[clip.assetID]?.submitted, false)
        let premature = await mail.commits
        XCTAssertTrue(premature.isEmpty)
        try await drain(requester)
        let sent = try await requester.state()
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)
        let parts = await mail.uploaded
        XCTAssertEqual(parts, [0])
    }

    func testRejectedReceiptFailsDependentDirectAndGroupVideoEvenDuringBackoff() async throws {
        let (owner, issuer, requester) = try await setup()
        let group = try await owner.service.create(title: "Club", peers: [issuer.id, requester.id])
        try await issuer.service.refresh()
        try await requester.service.refresh()
        _ = try await pendingReceipt(issuer: issuer, requester: requester)
        let direct = try await send(requester, to: issuer)
        let clip = try seal(requester)
        let roster = try await requester.state().audience(for: group)
        _ = try await requester.exchange.sendVideo(clip, draft: draft, to: .group(group), playback: .once,
                                                     retention: .once, expectedPolicy: nil, audience: roster)
        let later = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        try await requester.vault.transaction { state in
            state.videoOutbox[direct.assetID]?.retry.after = later
        }
        await mail.fail("beforeStore")
        do { try await requester.sync(); XCTFail("Expected lost retry") } catch URLError.timedOut {}
        let premature = await mail.reservation
        XCTAssertNil(premature)
        await mail.fail("rejectControl")
        try await requester.sync()
        let failed = try await requester.state()
        XCTAssertEqual(failed.history[direct.assetID]?.status, .failed)
        XCTAssertEqual(failed.history[clip.assetID]?.progress?.failed, 2)
        XCTAssertTrue(failed.videoOutbox.isEmpty)
        XCTAssertTrue(failed.videoAssets.isEmpty)
        let commits = await mail.commits
        XCTAssertTrue(commits.isEmpty)
    }

    func testDeliveryDigestVectors() throws {
        let sender = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let recipient = "22222222-2222-4222-8222-222222222222"
        let attachment = "44444444-4444-4444-8444-444444444444"
        let packet = Data([255, 239])
        let text = Envelope(deliveryID: UUID().relayID, recipient: recipient, expiresAt: 1_800_000_000_000,
                            kind: 2, packet: packet, attachmentID: nil, ciphertext: nil, sender: nil)
        XCTAssertEqual(try text.digest(sender: sender).base64EncodedString(), "CIY7vNVnnJSl/ChIynfedb4jndk2ptC/bqBpOWCASwg=")
        let manifest = VideoManifest(attachmentID: UUID(uuidString: attachment)!, parts: [
            .init(index: 0, size: 4_194_304, digest: Data(base64Encoded: "u5+N9hR00l5x+gByIxjNOHOWyhc2YF4SSIIcwN49Ovg=")!),
            .init(index: 1, size: 29, digest: Data(base64Encoded: "EeQxwhXFvTNM7L1DFIJ07fP/29bNZHn+J5V3++X1LOY=")!)
        ])
        let video = Envelope(deliveryID: UUID().relayID, recipient: recipient, expiresAt: 1_800_000_000_000,
                             kind: 2, packet: packet, attachmentID: attachment, ciphertext: nil, sender: nil,
                             videoManifest: manifest)
        XCTAssertEqual(try video.digest(sender: sender).base64EncodedString(), "/WUxqO7uNOw2+V+oZNA0u2akEGOxIcMoMMjLRjJ9+ZY=")
    }

    func testResumePreservesBytesAfterQualityChange() async throws {
        let (a, b, _) = try await setup()
        let original = try await send(a, to: b, twoParts: true)
        let queued = try await a.state()
        XCTAssertTrue(queued.videos.isEmpty)
        XCTAssertNil(try PropertyListEncoder().encode(queued).range(of: original.key))
        await mail.fail("part")
        let start = Date()
        do { try await a.sync(now: start); XCTFail("Lost upload response") } catch URLError.timedOut {}
        try await a.vault.transaction { $0.videoQuality = .uhd30 }
        let restart = GroupPhone(namespace: a.namespace, card: a.card, vault: try Vault(namespace: a.namespace), relay: a.relay)
        try await restart.sync(now: start)
        let attempts = await mail.uploaded
        XCTAssertEqual(attempts, [0])
        await mail.fail("commit")
        do { try await drain(restart, now: start + 90); XCTFail("Lost commit response") } catch URLError.timedOut {}
        try await drain(restart, now: start + 180)
        let uploadedIndexes = await mail.uploaded
        XCTAssertEqual(uploadedIndexes, [0, 1])
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.first, commits.last)
        let reservation = await mail.reservation
        let reserve = try XCTUnwrap(reservation)
        XCTAssertNil(reserve.range(of: Data(original.key.base64EncodedString().utf8)))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(commits.first)) as? [String: Any])
        let delivery = try XCTUnwrap((body["deliveries"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(delivery.keys), ["recipient", "packet", "kind", "expiresAt", "attachmentID", "videoManifest", "deliveryID"])
        let sent = try await restart.state()
        XCTAssertEqual(sent.history[original.assetID]?.status, .sent)
        XCTAssertTrue(sent.videoAssets.isEmpty)
        try await b.sync()
        let partial = try await b.state()
        XCTAssertTrue(partial.history.isEmpty && partial.videos.isEmpty && partial.receipts.isEmpty)
        XCTAssertEqual(partial.videoDownloads.values.first, original.manifest)
        let reopened = GroupPhone(namespace: b.namespace, card: b.card, vault: try Vault(namespace: b.namespace), relay: b.relay)
        try await drain(reopened)
        let received = try await reopened.state()
        let retry = try XCTUnwrap(received.videos.values.first)
        XCTAssertEqual(retry.manifest, original.manifest)
        XCTAssertEqual(retry.quality, .hd60)
        XCTAssertEqual(retry.key, original.key)
        XCTAssertEqual(received.history.values.first?.content, .video(retention: .replay, playback: .loop, durationMS: 2_345))
        XCTAssertEqual(received.history.values.first?.temporaryExpiry, Date(timeIntervalSince1970: Double(retry.expiresAt - 120_000) / 1000))
        let reads = await mail.reads
        XCTAssertEqual(reads, [0, 1])
        let advertised = await mail.advertised
        XCTAssertEqual(advertised, [a.id.relayID, b.id.relayID])
    }

    func testNoAckOnCorruptionOrTrustLoss() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        await mail.fail("corrupt")
        do { try await b.sync(); XCTFail("A substituted part must fail") } catch VideoParts.Failure.invalidPart {}
        let failed = try await b.state()
        XCTAssertTrue(failed.history.isEmpty && failed.receipts.isEmpty && failed.videoAssets.isEmpty)
        await mail.interceptRead { try await b.vault.transaction { $0.suspend(a.id) } }
        try await b.sync(now: Date() + 90)
        let blocked = try await b.state()
        XCTAssertTrue(blocked.history.isEmpty && blocked.receipts.isEmpty && blocked.videoAssets.isEmpty)
        XCTAssertTrue(blocked.videoDownloads.isEmpty)
        let acks = await mail.acks
        XCTAssertTrue(acks.isEmpty)
        let reads = await mail.reads
        XCTAssertEqual(reads, [0, 0])
    }

    func testDelayedVideoDoesNotBlockText() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        _ = try await a.exchange.sendText("later", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        await mail.fail("delay")
        do { try await b.sync(); XCTFail("Read timeout") } catch URLError.timedOut {}
        let delayed = try await b.state()
        XCTAssertEqual(delayed.history.values.map(\.content), [.text("later")])
        try await drain(b, now: Date() + 90)
        let final = try await b.state()
        XCTAssertEqual(final.history.count, 2)
        XCTAssertEqual(final.videos.count, 1)
    }

    func testUnavailableFetchStillReportsFailureAndRetries() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        try await drain(a)
        await mail.fail("fetch")
        do { try await b.sync(); XCTFail("Unavailable relay") }
        catch Relay.Failure.status(503) {}
        try await drain(b)
        let received = try await b.state()
        XCTAssertEqual(received.videos.values.map(\.key), [clip.key])
    }

    func testClosedFetchDoesNotInterruptAnotherSendersMultipartVideo() async throws {
        let (a, b, c) = try await setup()
        for peer in [b, c] {
            _ = try await a.exchange.sendText("hello", to: peer.id, expectedPolicy: .initial)
            try await drain(a)
            try await drain(peer)
        }
        _ = try await send(b, to: a)
        try await drain(b)
        let closed = try await mail.closeOnFetch()
        let healthy = try await send(c, to: a, twoParts: true)
        try await drain(c)
        let more = try await a.exchange.sync(now: Date())
        XCTAssertTrue(more)
        try await drain(a)
        let received = try await a.state()
        XCTAssertEqual(received.videos.values.map(\.key), [healthy.key])
        let acks = await mail.acks
        XCTAssertFalse(acks.contains(closed))
        let closedID = try XCTUnwrap(UUID(uuidString: closed))
        XCTAssertNil(received.receipts[.delivery(sender: b.id, id: closedID)])
    }

    func testDisconnectAfterSendPreflightStillQueuesRecording() async throws {
        let (a, b, _) = try await setup()
        let session = Session(vault: a.vault, relay: a.relay, camera: Camera())
        session.active = true
        defer { session.setActive(false) }
        await session.refresh()
        let files = try a.vault.videoFiles
        let movie = try await SyntheticScenario.movie(files, quality: .hd60, audio: false)
        session.finishCapture(movie, generation: session.camera.generation)
        let review = try XCTUnwrap(session.videoReview)
        review.bind(await a.vault.viewingAccess(for: b.id))
        await mail.interceptSupport { [mail] in await mail.fail("offline") }
        await session.sendVideo(playback: .once, retention: .once, to: .direct(b.id), audience: nil, policy: nil)
        XCTAssertNil(session.alert)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movie.url.path))
        let queued = try await a.state()
        let (id, send) = try XCTUnwrap(queued.videoOutbox.first)
        XCTAssertEqual(send.copies.map(\.peer), [b.card])
        XCTAssertEqual(queued.history[id]?.status, .queued)
        let part = try XCTUnwrap(queued.videoAssets[id]?.parts.first)
        _ = try VideoParts.ciphertext(part, assetID: id, in: files.committed)
    }

    func testCredentialReplacementDuringCapabilityCheckInvalidatesPreflight() async throws {
        let (a, b, _) = try await setup()
        await mail.interceptSupport {
            try await a.vault.transaction { $0.account = Account(card: a.card, credential: Data([2]), pending: []) }
        }
        do {
            _ = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil)
            XCTFail("The capability response belongs to the previous account")
        } catch Pairing.Failure.identityChanged {}
    }

    func testCredentialReplacementAfterPreflightPreventsPublication() async throws {
        let (a, b, _) = try await setup()
        let review = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil)
        let clip = try seal(a)
        try await a.vault.transaction { $0.account = Account(card: a.card, credential: Data([2]), pending: []) }
        do {
            _ = try await a.exchange.sendVideo(clip, draft: draft, reviewed: review, playback: .once,
                                               retention: .once, expectedPolicy: nil)
            XCTFail("The previous account reviewed this recording")
        } catch Pairing.Failure.identityChanged {}
        let state = try await a.state()
        XCTAssertTrue(state.videoOutbox.isEmpty && state.history.isEmpty && state.videoAssets.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: a.vault.videoFiles.staging.path).isEmpty)
    }

    func testReverificationCannotRestoreSendPreflight() async throws {
        let (a, b, _) = try await setup()
        await mail.interceptSupport {
            try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = false }
            try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = true }
        }
        do { _ = try await send(a, to: b); XCTFail("Revoked preflight") }
        catch Pairing.Failure.identityChanged {}
        let state = try await a.state()
        XCTAssertTrue(state.videoOutbox.isEmpty && state.history.isEmpty && state.videoAssets.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: a.vault.videoFiles.staging.path).isEmpty)
    }

    func testSealedRecordingCannotUseRevokedPreflightAfterReverification() async throws {
        let (a, b, _) = try await setup()
        let review = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil)
        let clip = try seal(a)
        try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = false }
        try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = true }
        do {
            _ = try await a.exchange.sendVideo(clip, draft: draft, reviewed: review, playback: .once,
                                               retention: .once, expectedPolicy: nil)
            XCTFail("A previous grant cannot authorize this recording")
        } catch Pairing.Failure.identityChanged {}
        let state = try await a.state()
        XCTAssertTrue(state.videoOutbox.isEmpty && state.history.isEmpty && state.videoAssets.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: a.vault.videoFiles.staging.path).isEmpty)
    }

    func testUnsupportedEncryptedDescriptorDoesNotBlockLaterText() async throws {
        // Establish the session from the receiving phone so both replies
        // use ordinary Signal messages, without a new prekey handshake.
        let (b, a, _) = try await setup()
        _ = try await b.exchange.sendText("hello", to: a.id, expectedPolicy: .initial)
        try await drain(b)
        try await drain(a)
        let before = try await b.state()
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await drain(a)
        let future = try await a.vault.transaction { state in
            let descriptor = try XCTUnwrap(state.videos[clip.assetID])
            let data = try JSONEncoder().encode(descriptor)
            var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            payload["version"] = 2
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            let packet = try engine.seal(JSONSerialization.data(withJSONObject: payload), to: b.id)
            state.records = try engine.records()
            return Envelope(deliveryID: descriptor.deliveryID.relayID, recipient: b.id.relayID,
                            expiresAt: descriptor.expiresAt, kind: packet.kind, packet: packet.bytes,
                            attachmentID: clip.manifest.attachmentID.relayID, ciphertext: nil,
                            sender: a.id.relayID, videoManifest: clip.manifest)
        }
        XCTAssertEqual(future.kind, 2)
        try await mail.redeliver(future)
        do { try await b.sync(); XCTFail("Unsupported encrypted video") }
        catch VideoDescriptor.Failure.invalidDescriptor {}
        let rejected = try await b.state()
        XCTAssertEqual(rejected.history.count, before.history.count)
        XCTAssertTrue(rejected.videoAssets.isEmpty)
        XCTAssertEqual(rejected.receipts, before.receipts)
        _ = try await a.exchange.sendText("after unsupported video", to: b.id, expectedPolicy: .initial)
        try await drain(a)
        try await drain(b)
        let received = try await b.state()
        XCTAssertEqual(received.history.values.filter { !$0.outgoing }.map(\.content), [.text("after unsupported video")])
        let acks = await mail.acks
        XCTAssertEqual(acks.count, 2)
        XCTAssertFalse(acks.contains(future.deliveryID))
    }

    func testLegacyClientAndChangedTimerRequireNewReview() async throws {
        let (a, b, _) = try await setup()
        await mail.fail("legacy")
        do { _ = try await send(a, to: b); XCTFail("Legacy recipient") } catch VideoTransfer.Failure.unsupported {}
        let clip = try seal(a)
        _ = try await a.exchange.setDuration(.oneHour, for: b.id)
        do {
            _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                               retention: .saved, expectedPolicy: .initial, audience: nil)
            XCTFail("The sender has not accepted this duration")
        } catch Exchange.Failure.policyChanged {}
        let failed = try await a.state()
        XCTAssertTrue(failed.videoAssets.isEmpty && failed.videos.isEmpty && failed.history.count == 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: a.vault.videoFiles.staging.path).isEmpty)
        let reservation = await mail.reservation
        XCTAssertNil(reservation)
    }

    func testChangedRosterStopsUncommittedTransfer() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(id), playback: .once,
                                           retention: .once, expectedPolicy: nil, audience: roster)
        try await a.sync()
        try await a.service.remove(c.id, from: roster)
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.history[clip.assetID]?.progress?.requiresReview, true)
        XCTAssertEqual(state.history[clip.assetID]?.progress?.failed, 2)
        XCTAssertTrue(state.videoAssets.isEmpty)
        let commits = await mail.commits
        XCTAssertTrue(commits.isEmpty)
    }

    func testGroupUsesOneAssetSeparatePacketsAndFrozenPartialRetry() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let clip = try seal(a)
        let message = try await a.exchange.sendVideo(clip, draft: draft, to: .group(id), playback: .loop,
                                                     retention: .saved, expectedPolicy: .initial, audience: roster)
        await mail.fail("partial")
        try await drain(a)
        let partial = try await a.state()
        XCTAssertEqual(partial.history[clip.assetID]?.progress?.sent, 1)
        XCTAssertEqual(partial.history[clip.assetID]?.progress?.queued, 1)
        try await a.service.remove(c.id, from: roster)
        try await drain(a, now: Date() + 120)
        let sent = try await a.state()
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)
        XCTAssertEqual(sent.videos[clip.assetID]?.key, clip.key)
        let commits = await mail.commits
        XCTAssertEqual(commits.first, commits.last)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(commits.first)) as? [String: Any])
        let copies = try XCTUnwrap(body["deliveries"] as? [[String: Any]])
        XCTAssertEqual(Set(copies.compactMap { $0["packet"] as? String }).count, 2)
        XCTAssertEqual(Set(copies.compactMap { $0["attachmentID"] as? String }), [clip.manifest.attachmentID.relayID])
        let uploaded = await mail.uploaded
        XCTAssertEqual(uploaded, [0])
        try await drain(b)
        let accepted = try await b.state()
        let item = try XCTUnwrap(accepted.history.values.first)
        XCTAssertEqual(item.group?.messageID, message)
        XCTAssertEqual(item.group?.owner, roster.member(b.id))
        XCTAssertTrue(accepted.canView(item))
        XCTAssertEqual(accepted.videos[item.id]?.key, clip.key)
        XCTAssertEqual(item.policy, .initial)
    }

    func testRejectedLinkAfterDeparturePreservesIndependentPartialGroupCommit() async throws {
        let (owner, member, author, _) = try await mail.groups.phones(namespaces)
        let group = try await owner.service.create(title: "Club", peers: [member.id, author.id])
        for phone in [member, author] { try await phone.service.refresh() }
        try await member.verify(author, in: group)
        try await author.verify(member, in: group)
        for phone in [member, author, member] { try await phone.sync() }
        let before = try await author.state()
        XCTAssertFalse(before.canTransferVideo(to: member.id))
        let roster = try before.audience(for: group)

        let sender = try connected(author), issuer = try connected(member)
        let clip = try seal(sender)
        _ = try await sender.exchange.sendVideo(clip, draft: draft, to: .group(group), playback: .once,
                                               retention: .once, expectedPolicy: nil, audience: roster)
        await mail.fail("partial-" + issuer.id.relayID)
        try await drain(sender)
        let partial = try await sender.state()
        XCTAssertEqual(partial.videoOutbox[clip.assetID]?.admitted, true)
        XCTAssertEqual(partial.history[clip.assetID]?.progress?.recipients[issuer.id], .queued)
        XCTAssertEqual(partial.history[clip.assetID]?.progress?.recipients[owner.id], .sent)

        try await owner.service.remove(issuer.id, from: roster)
        try await sender.service.refresh()
        _ = try await pendingReceipt(issuer: issuer, requester: sender)
        await mail.fail("rejectControl")
        try await sender.sync()
        let rejected = try await sender.state()
        XCTAssertFalse(rejected.awaitsFriendConfirmation(issuer.id))
        XCTAssertFalse(rejected.canTransferVideo(to: issuer.id))
        XCTAssertFalse(rejected.canMessage(issuer.id, in: .group(group)))
        XCTAssertEqual(rejected.history[clip.assetID]?.status, .partial)

        try await drain(sender, now: Date() + 120)
        let sent = try await sender.state()
        XCTAssertEqual(sent.history[clip.assetID]?.progress?.sent, 2)
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.first, commits.last)
        let uploads = await mail.uploaded
        XCTAssertEqual(uploads, [0])
        try await drain(issuer)
        let received = try await issuer.state()
        let copy = try XCTUnwrap(received.videos.values.first)
        XCTAssertEqual(copy.key, clip.key)
        XCTAssertEqual(copy.context?.owner, roster.member(issuer.id))
        XCTAssertFalse(received.canTransferVideo(to: sender.id))
    }

    func testReceivedVideoReceiptSurvivesSpentKeyAndDoesNotChangeReplayPolicy() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        try await drain(a)
        try await drain(b)
        try await drain(a)
        let delivered = try await a.state()
        XCTAssertEqual(delivered.history[clip.assetID]?.openedCount, 0)
        try await b.vault.transaction { state in
            let id = try XCTUnwrap(state.videos.keys.first)
            _ = try state.consumeVideo(id, in: .direct(a.id), now: Date(), allowReplay: true)
            XCTAssertNil(state.videos[id])
            XCTAssertNil(state.pendingOpens?[id])
            state.noteSnapDisplayed(id, at: Date())
            XCTAssertNotNil(state.pendingOpens?[id])
        }
        try await drain(b)
        try await drain(a)
        let received = try await a.state()
        XCTAssertEqual(received.history[clip.assetID]?.openedBy, [b.id])
        XCTAssertEqual(received.history[clip.assetID]?.deadline, delivered.history[clip.assetID]?.deadline)
        XCTAssertTrue(received.videos.isEmpty)
    }

    func testLostAckCannotRestoreSpentView() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        await mail.fail("ack")
        do { try await b.sync(); XCTFail("Lost acknowledgement") } catch URLError.timedOut {}
        try await b.vault.transaction { state in
            let id = try XCTUnwrap(state.videos.keys.first)
            state.removeVideo(assetID: id)
        }
        try await drain(b)
        let spent = try await b.state()
        XCTAssertTrue(spent.videos.isEmpty && spent.videoAssets.isEmpty)
        let fetches = await mail.fetches
        let reads = await mail.reads
        XCTAssertEqual(fetches, 1)
        XCTAssertEqual(reads, [0])
    }

    func testCredentialReplacementDuringStatusPreventsCommit() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        try await a.sync()
        let started = try await a.state()
        let upload = try XCTUnwrap(started.videoOutbox[clip.assetID]?.uploadID)
        await mail.interceptStatus {
            try await a.vault.transaction { $0.account = Account(card: a.card, credential: Data([2]), pending: []) }
        }
        do { try await a.sync(); XCTFail("The previous account cannot continue the upload") }
        catch Pairing.Failure.identityChanged {}
        let commits = await mail.commits
        XCTAssertTrue(commits.isEmpty)
        let state = try await a.state()
        XCTAssertEqual(state.videoOutbox[clip.assetID]?.uploadID, upload)
        XCTAssertEqual(state.videoOutbox[clip.assetID]?.submitted, false)
        XCTAssertEqual(state.videoOutbox[clip.assetID]?.retry.after, 0)
    }

    func testCredentialReplacementDuringReadPreventsAcceptanceAndAck() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        await mail.interceptRead {
            try await b.vault.transaction { $0.account = Account(card: b.card, credential: Data([2]), pending: []) }
        }
        do { try await b.sync(); XCTFail("The previous account cannot accept the download") }
        catch Pairing.Failure.identityChanged {}
        let state = try await b.state()
        XCTAssertTrue(state.history.isEmpty && state.videoAssets.isEmpty && state.receipts.isEmpty)
        XCTAssertEqual(state.videoInbox.values.first?.retry.after, 0)
        let acks = await mail.acks
        XCTAssertTrue(acks.isEmpty)
    }

    func testDirectTrustRecheckedAfterStatus() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await a.sync()
        await mail.interceptStatus {
            try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = false }
        }
        try await a.sync()
        let failed = try await a.state()
        XCTAssertEqual(failed.history[clip.assetID]?.status, .failed)
        XCTAssertNil(failed.video(for: clip.assetID, in: .direct(b.id), now: Date()))
        let commits = await mail.commits
        XCTAssertTrue(commits.isEmpty)
    }

    func testSavedCopyCanExpireBeforeOriginalDeliveryWindow() async throws {
        let (a, b, _) = try await setup()
        _ = try await a.exchange.setDuration(.fiveMinutes, for: b.id)
        let policy = try await a.state().policy(for: b.id)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: policy, audience: nil)
        try await a.sync()
        let expired = try await a.vault.transaction { state in
            _ = state.sweepPhotos(at: Date() + 301)
            return state
        }
        XCTAssertNil(expired.videos[clip.assetID])
        XCTAssertNil(expired.history[clip.assetID])
        XCTAssertEqual(expired.videoAssets[clip.assetID], clip.manifest)
        try await drain(a, now: Date() + 302)
        let delivered = try await a.state()
        XCTAssertTrue(delivered.videoAssets.isEmpty)
        try await drain(b, now: Date() + 303)
        let incoming = try await b.state()
        let item = try XCTUnwrap(incoming.history.values.first { if case .video = $0.content { return true }; return false })
        XCTAssertNil(item.deadline)
        XCTAssertEqual(incoming.video(for: item.id, in: .direct(a.id), now: Date() + 90_000)?.key, clip.key)
        XCTAssertNil(incoming.video(for: item.id, in: .group(a.id), now: Date()))
    }

    func testOriginalReservationCapStopsRetryAndReleasesBytes() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        try await a.sync()
        try await drain(a, now: Date() + 86_300)
        let expired = try await a.state()
        XCTAssertTrue(expired.videoAssets.isEmpty)
        XCTAssertEqual(expired.history[clip.assetID]?.status, .failed)
        let commits = await mail.commits
        XCTAssertTrue(commits.isEmpty)
    }

    func testPermanentConflictRetiresUnsentBytes() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        await mail.fail("stale")
        try await drain(a)
        try await drain(a, now: Date() + 120)
        let failed = try await a.state()
        XCTAssertEqual(failed.history[clip.assetID]?.status, .failed)
        XCTAssertTrue(failed.videoAssets.isEmpty)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 1)
    }

    func testUnadmittedQuotaFailureCannotBypassReview() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(id), playback: .once,
                                           retention: .once, expectedPolicy: nil, audience: roster)
        await mail.fail("quota")
        do { try await drain(a); XCTFail("Quota") } catch Relay.Failure.status(429) {}
        try await a.service.remove(c.id, from: roster)
        try await drain(a, now: Date() + 120)
        let refused = try await a.state()
        XCTAssertEqual(refused.history[clip.assetID]?.progress?.requiresReview, true)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 1)
    }

    func testChangedManifestCannotAdvanceSignalOrKeepCorruptStaging() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        await mail.fail("swap")
        do { try await b.sync(); XCTFail("Wrong manifest") } catch VideoDescriptor.Failure.invalidDescriptor {}
        let rejected = try await b.state()
        XCTAssertTrue(rejected.history.isEmpty && rejected.receipts.isEmpty && rejected.videoDownloads.isEmpty)
        let acks = await mail.acks
        XCTAssertTrue(acks.isEmpty)
        try await drain(b, now: Date() + 90)
        let recovered = try await b.state()
        XCTAssertEqual(recovered.videos.count, 1)
    }

    func testInterruptedDownloadWithCorruptLocalPartCanRecover() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b, twoParts: true)
        try await drain(a)
        try await b.sync()
        let staged = try await b.state()
        let id = try XCTUnwrap(staged.videoDownloads.keys.first)
        let part = try b.vault.videoFiles.staging.appending(path: id.uuidString).appending(path: "0.part")
        try Data([1]).write(to: part)
        do { try await b.sync(); XCTFail("Invalid staging") } catch VideoParts.Failure.invalidPart {}
        let rejected = try await b.state()
        XCTAssertTrue(rejected.videoAssets.isEmpty && rejected.receipts.isEmpty)
        try await drain(b, now: Date() + 90)
        let received = try await b.state()
        XCTAssertEqual(received.videos.count, 1)
    }

    func testFreshSignalWrapCannotRestoreSpentLogicalMessage() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        try await drain(b)
        let descriptor = try await b.vault.transaction { state in
            let (asset, copy) = try XCTUnwrap(state.videos.first)
            state.removeVideo(assetID: asset)
            return copy
        }
        let replacement = try await a.vault.transaction { state in
            var duplicate = descriptor
            duplicate.deliveryID = UUID()
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            let packet = try engine.seal(JSONEncoder().encode(duplicate), to: b.id)
            state.records = try engine.records()
            return Envelope(deliveryID: duplicate.deliveryID.relayID, recipient: b.id.relayID,
                            expiresAt: duplicate.expiresAt, kind: packet.kind, packet: packet.bytes,
                            attachmentID: duplicate.manifest.attachmentID.relayID, ciphertext: nil,
                            sender: a.id.relayID, videoManifest: duplicate.manifest)
        }
        try await mail.redeliver(replacement)
        try await drain(b)
        let spent = try await b.state()
        XCTAssertTrue(spent.videos.isEmpty && spent.videoAssets.isEmpty && spent.videoDownloads.isEmpty)
        XCTAssertEqual(spent.history.count, 1)
        let acks = await mail.acks
        XCTAssertEqual(acks.last, replacement.deliveryID)
    }

    func testWrongGroupMembershipPeriodCannotReadAnyPart() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        _ = try await a.exchange.sendVideo(seal(a), draft: draft, to: .group(id), playback: .once,
                                           retention: .once, expectedPolicy: nil, audience: roster)
        try await drain(a)
        await mail.fail("period")
        try await b.sync()
        let received = try await b.state()
        XCTAssertTrue(received.videos.isEmpty && received.history.isEmpty)
        let reads = await mail.reads
        XCTAssertTrue(reads.isEmpty)
    }

    func testInvalidDescriptorDoesNotStarveLaterVideoAfterRestart() async throws {
        try await checkRejectedDelivery(missing: false)
    }

    func testMissingPartDoesNotStarveLaterVideoAfterRestart() async throws {
        try await checkRejectedDelivery(missing: true)
    }

    private func checkRejectedDelivery(missing: Bool) async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        try await drain(a)
        let bad = try await mail.damageFirstDelivery(missing: missing)
        let healthy = try await send(a, to: b)
        try await drain(a)
        let now = Date()
        do { try await b.sync(now: now) } catch VideoDescriptor.Failure.invalidDescriptor where !missing {}
        let restarted = GroupPhone(namespace: b.namespace, card: b.card, vault: try Vault(namespace: b.namespace), relay: b.relay)
        try await drain(restarted, now: now + 1)
        try await drain(restarted, now: now + 90)
        let state = try await restarted.state()
        XCTAssertEqual(state.videos.values.map(\.key), [healthy.key])
        XCTAssertTrue(state.videoDownloads.isEmpty)
        let acks = await mail.acks
        XCTAssertEqual(acks.count, 1)
        XCTAssertFalse(acks.contains(bad))
        let reads = await mail.reads
        XCTAssertEqual(reads, [0, 0])
    }

    func testRejectedCommitsReleaseBothUnfinishedSlots() async throws {
        let (a, b, c) = try await setup()
        let group = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: group)
        for _ in 0..<2 {
            let clip = try seal(a)
            _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(group), playback: .once,
                                               retention: .once, expectedPolicy: nil, audience: roster)
            await mail.fail("stale")
            try await drain(a)
            let rejected = try await a.state()
            XCTAssertEqual(rejected.history[clip.assetID]?.progress?.requiresReview, true)
        }
        let valid = try await send(a, to: b)
        try await drain(a)
        let final = try await a.state()
        XCTAssertEqual(final.history[valid.assetID]?.status, .sent)
        let cancelled = await mail.cancellations
        XCTAssertEqual(Set(cancelled).count, 2)
        try await drain(b)
        let received = try await b.state()
        XCTAssertEqual(received.videos.values.first?.key, valid.key)
    }

    func testLostCancelAfterRejectedFirstPartRetriesOnlyItsReservation() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        await mail.fail("rejectPart")
        await mail.fail("cancelReply")
        let now = Date()
        try await drain(a, now: now)
        let failed = try await a.state()
        XCTAssertTrue(failed.videoAssets.isEmpty)
        let restarted = GroupPhone(namespace: a.namespace, card: a.card, vault: try Vault(namespace: a.namespace), relay: a.relay)
        try await drain(restarted, now: now + 1)
        let first = await mail.cancellations
        XCTAssertEqual(first.count, 1)
        try await drain(restarted, now: now + 90)
        let retried = await mail.cancellations
        XCTAssertEqual(retried.count, 2)
        XCTAssertEqual(retried.last, first.first)
        let uploads = await mail.uploaded
        XCTAssertEqual(uploads, [0])
    }

    func testCancellationRetryStopsAtCappedDeadline() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        await mail.fail("rejectPart")
        await mail.fail("cancel")
        let now = Date()
        try await drain(a, now: now)
        try await drain(a, now: now + 86_300)
        let attempts = await mail.cancellations
        XCTAssertEqual(attempts.count, 1)
        let expired = try await a.state()
        XCTAssertTrue(expired.videoCancellations.isEmpty)
    }

    private func partialGroupSend() async throws -> (GroupPhone, GroupPhone, GroupPhone, SealedVideo) {
        let (a, b, c) = try await setup()
        let group = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: group)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(group), playback: .once,
                                           retention: .once, expectedPolicy: nil, audience: roster)
        await mail.fail("partial")
        try await drain(a)
        let sorted = [b, c].sorted { $0.id.relayID < $1.id.relayID }
        return (a, sorted[0], sorted[1], clip)
    }

    func testPendingReceiptForCompletedRecipientDoesNotBlockAdmittedRetry() async throws {
        let (sender, completed, pending, clip) = try await partialGroupSend()
        try await drain(completed)
        let receipt = try await pendingReceipt(issuer: completed, requester: sender, compared: true)
        let partial = try await sender.state()
        let send = try XCTUnwrap(partial.videoOutbox[clip.assetID])
        XCTAssertEqual(send.admitted, true)
        XCTAssertEqual(send.progress.recipients[completed.id], .sent)
        XCTAssertEqual(send.progress.recipients[pending.id], .queued)

        // Advance only video work so the acknowledgement stays queued.
        let transfer = VideoTransfer(vault: sender.vault, relay: sender.relay)
        _ = try await transfer.step(now: Date() + 120)
        let sent = try await sender.state()
        XCTAssertEqual(sent.friendOutbox[receipt.deliveryID], receipt)
        XCTAssertTrue(sent.awaitsFriendConfirmation(completed.id))
        XCTAssertEqual(sent.history[clip.assetID]?.progress?.sent, 2)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.first, commits.last)
        let uploads = await mail.uploaded
        XCTAssertEqual(uploads, [0])
        try await drain(pending)
        let received = try await pending.state()
        XCTAssertEqual(received.videos.values.first?.key, clip.key)
    }

    func testPendingReceiptForUnresolvedRecipientHoldsAdmittedRetry() async throws {
        let (sender, _, pending, clip) = try await partialGroupSend()
        _ = try await pendingReceipt(issuer: pending, requester: sender, compared: true)
        let transfer = VideoTransfer(vault: sender.vault, relay: sender.relay)
        let more = try await transfer.step(now: Date() + 120)
        XCTAssertFalse(more)
        let held = try await sender.state()
        XCTAssertTrue(held.awaitsFriendConfirmation(pending.id))
        XCTAssertEqual(held.videoOutbox[clip.assetID]?.admitted, true)
        XCTAssertEqual(held.history[clip.assetID]?.progress?.recipients[pending.id], .queued)
        let attempts = await mail.commits
        XCTAssertEqual(attempts.count, 1)
        try await drain(sender, now: Date() + 120)
        let sent = try await sender.state()
        XCTAssertFalse(sent.awaitsFriendConfirmation(pending.id))
        XCTAssertEqual(sent.history[clip.assetID]?.progress?.sent, 2)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.first, commits.last)
    }

    func testSuspendingCompletedRecipientDoesNotBlockAdmittedRetry() async throws {
        let (a, completed, pending, clip) = try await partialGroupSend()
        try await drain(completed)
        try await a.vault.transaction { $0.suspend(completed.id) }
        try await drain(a, now: Date() + 120)
        let sent = try await a.state()
        XCTAssertEqual(sent.history[clip.assetID]?.progress?.sent, 2)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.first, commits.last)
        try await drain(pending)
        let received = try await pending.state()
        XCTAssertEqual(received.videos.values.first?.key, clip.key)
    }

    func testAdmittedRetryRejectsChangedPacketEvenForCompletedRecipient() async throws {
        let (a, _, _, clip) = try await partialGroupSend()
        try await a.vault.transaction { state in
            let send = try XCTUnwrap(state.videoOutbox[clip.assetID])
            var copies = send.copies
            copies[0] = VideoSend.Copy(peer: copies[0].peer, deliveryID: copies[0].deliveryID, packet: copies[1].packet)
            state.videoOutbox[clip.assetID] = VideoSend(
                sender: send.sender, messageID: send.messageID, expiresAt: send.expiresAt, batch: send.batch,
                copies: copies, generations: send.generations, policy: send.policy, deadline: send.deadline,
                progress: send.progress, uploadID: send.uploadID, submitted: send.submitted, admitted: send.admitted
            )
        }
        try await drain(a, now: Date() + 120)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 1)
        let state = try await a.state()
        XCTAssertEqual(state.history[clip.assetID]?.progress?.failed, 1)
    }

    func testSuspensionAfterPartialAdmissionLeavesPublishedCopyAvailable() async throws {
        let (a, completed, pending, clip) = try await partialGroupSend()
        try await a.vault.transaction { $0.suspend(pending.id) }
        try await drain(a, now: Date() + 120)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 1)
        let sent = try await a.state()
        XCTAssertEqual(sent.history[clip.assetID]?.progress?.failed, 1)
        let attempts = await mail.cancellations
        XCTAssertTrue(attempts.isEmpty)
        try await drain(completed)
        let delivered = try await completed.state()
        XCTAssertEqual(delivered.videos.values.first?.key, clip.key)
    }
}
