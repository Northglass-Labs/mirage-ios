import CryptoKit
import Foundation
import SignalKit
import Synchronization
import UIKit
import XCTest
@testable import Mirage

// Real Signal sessions and vaults. Only the relay is replaced.
actor VideoMailbox {
    typealias Object = [String: Any]
    let groups = GroupMailbox()
    private var upload = UUID().relayID
    private var open = Set<String>()
    private var admitted = Set<String>()
    private var delivered: [String: [Int: Data]] = [:]
    private var unavailable = Set<String>()
    private(set) var cancellations: [String] = []
    private var messages: [String: Object] = [:]
    // By upload ID. The relay allows two at once.
    private var reservations: [String: Data] = [:]
    private var parts: [String: [Int: Data]] = [:]
    private var refusals: [String: Int] = [:]
    private var faults: Set<String> = []
    private var onSupport: (@Sendable () async throws -> Void)?
    private var onRead: (@Sendable () async throws -> Void)?
    private var onFetch: (@Sendable () async throws -> Void)?
    private var onStatus: (@Sendable () async throws -> Void)?
    private var onPart: (@Sendable () async throws -> Void)?
    private var onCommit: (@Sendable () async throws -> Void)?
    private var accepted: [String: Data] = [:]
    private(set) var reservation: Data?
    /// The body and headers of every request.
    private(set) var requests: [Data] = []
    private(set) var routes: [String] = []
    func count(_ route: String) -> Int { routes.count { $0 == route } }
    private(set) var reserves: [Data] = []
    private(set) var uploaded: [Int] = []
    private(set) var commits: [Data] = []
    private(set) var reads: [Int] = []
    private(set) var acks: [String] = []
    private(set) var fetches = 0
    private(set) var advertised: [String: Int] = [:]
    private var older = Set<String>()
    private var withoutStories = Set<String>()
    private var withheld = Set<String>()

    /// This account last opened Mirage on Build 6.
    func downgrade(_ peer: UUID) { older.insert(peer.relayID) }
    func upgrade(_ peer: UUID) { older.remove(peer.relayID) }
    /// This account last opened Mirage on Build 12.
    func withoutStories(_ peer: UUID) { withoutStories.insert(peer.relayID) }
    func withStories(_ peer: UUID) { withoutStories.remove(peer.relayID) }
    func restore(_ fault: String) { faults.remove(fault) }
    /// Leave this delivery out of the listing for now.
    func withhold(_ delivery: UUID) { withheld.insert(delivery.relayID) }
    func release() { withheld = [] }
    func fail(_ fault: String) { faults.insert(fault) }
    /// Give every new copy for this person the same status until it's cleared.
    func refuse(_ peer: UUID, with status: Int?) { refusals[peer.relayID] = status }
    func interceptSupport(_ action: @escaping @Sendable () async throws -> Void) { onSupport = action }
    func interceptRead(_ action: @escaping @Sendable () async throws -> Void) { onRead = action }
    func interceptFetch(_ action: @escaping @Sendable () async throws -> Void) { onFetch = action }
    func interceptStatus(_ action: @escaping @Sendable () async throws -> Void) { onStatus = action }
    /// Before the relay has it.
    func interceptPart(_ action: @escaping @Sendable () async throws -> Void) { onPart = action }
    func interceptCommit(_ action: @escaping @Sendable () async throws -> Void) { onCommit = action }

    /// Digests left out of a reservation are checked against their packets alone.
    private func matches(_ reservation: Data, _ body: Object, sender: String) throws -> Bool {
        let reserved = try XCTUnwrap(JSONSerialization.jsonObject(with: reservation) as? Object)
        if let story = reserved["story"] as? Object {
            let entries = try XCTUnwrap(story["entries"] as? [Object]).map { [$0["recipient"], $0["deliveryID"]] as? [String] }
            let copies = try XCTUnwrap(body["deliveries"] as? [Object]).map { [$0["recipient"], $0["deliveryID"]] as? [String] }
            XCTAssertEqual(entries.map { $0?[0] ?? "" }, entries.map { $0?[0] ?? "" }.sorted())
            return body["batch"] == nil && copies == entries.filter { copies.contains($0) }
        }
        guard let expected = reserved["batch"] as? Object else { return body["batch"] == nil }
        var actual = try XCTUnwrap(body["batch"] as? Object)
        let entries = try XCTUnwrap(actual["entries"] as? [Object])
        for (entry, delivery) in zip(entries, try XCTUnwrap(body["deliveries"] as? [Object])) {
            let envelope = try JSONDecoder().decode(Envelope.self, from: JSONSerialization.data(withJSONObject: delivery))
            let digest = try envelope.digest(sender: XCTUnwrap(UUID(uuidString: sender)))
            guard entry["digest"] as? String == digest.base64EncodedString() else { return false }
        }
        if (expected["entries"] as? [Object])?.allSatisfy({ $0["digest"] == nil }) == true {
            actual["entries"] = entries.map { $0.filter { $0.key != "digest" } }
        }
        return NSDictionary(dictionary: actual).isEqual(to: expected)
    }

    /// The same commit again. Friends of a story can be missing from it by now.
    private func repeats(_ earlier: Data, _ body: Object) throws -> Bool {
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: earlier) as? Object)
        guard body["batch"] == nil, let known = first["deliveries"] as? [NSDictionary],
              let copies = body["deliveries"] as? [NSDictionary], known.count > 1
        else { return NSDictionary(dictionary: first).isEqual(to: body) }
        return copies.allSatisfy(known.contains)
    }

    /// An upload from before this relay existed, with all its parts.
    func resume(_ target: UUID, reservation: Data, parts stored: [Int: Data]) {
        open.insert(target.relayID)
        reservations[target.relayID] = reservation
        parts[target.relayID] = stored
    }

    /// How many deliveries wait for these people.
    func waiting(for people: UUID...) -> Int {
        messages.values.count { row in people.contains { $0.relayID == row["recipient"] as? String } }
    }

    /// Its parts are gone, as after its day.
    func lose(_ delivery: UUID) { unavailable.insert(delivery.relayID) }

    func redeliver(_ envelope: Envelope) throws {
        delivered[envelope.deliveryID] = parts[upload]
        messages[envelope.deliveryID] = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? Object)
    }

    /// Nothing waits here any more.
    func removeAll() { messages = [:] }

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
        requests.append(Data("\(request) \(request.allHTTPHeaderFields ?? [:])".utf8) + data)
        routes.append(request.url?.lastPathComponent ?? "")
        let sender = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.url?.query)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        let route = request.url?.lastPathComponent
        if route == "video-part" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(data.count))
            let target = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Upload"))
            XCTAssertTrue(open.contains(target))
            let index = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Part").flatMap(Int.init))
            uploaded.append(index)
            let action = onPart
            onPart = nil
            try await action?()
            if faults.remove("rejectPart") != nil { return (409, Data()) }
            parts[target, default: [:]][index] = data
            if faults.remove("part") != nil { throw URLError(.timedOut) }
            return (204, Data())
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        let id = body["deliveryID"] as? String
        func json(_ value: Any) throws -> (Int, Data) { (200, try JSONSerialization.data(withJSONObject: value)) }
        switch route {
        case "video-capability":
            let version = try XCTUnwrap(body["version"] as? Int)
            let ids = try XCTUnwrap(body["ids"] as? [String])
            if version == 2, faults.contains("version2") { throw URLError(.timedOut) }
            if version == 2, faults.contains("oldRelay") { return (400, Data()) }
            if version == 2, faults.contains("revoked") { return (401, Data()) }
            advertised[sender] = max(advertised[sender] ?? 0, version)
            // Only a check before sending asks about version 1.
            if !ids.isEmpty, version == 1 {
                let action = onSupport
                onSupport = nil
                try await action?()
                if faults.remove("legacy") != nil { return try json(["supported": Array(ids.dropLast())]) }
            }
            let missing = version == 3 ? older.union(withoutStories) : version == 2 ? older : []
            return try json(["supported": ids.filter { !missing.contains($0) }])
        case "video-reserve", "video-status":
            if route == "video-reserve" {
                reserves.append(data)
                if let known = reservations.first(where: { $0.value == data }) {
                    upload = known.key
                } else {
                    let entries = (body["batch"] as? Object)?["entries"] as? [Object] ?? []
                    let late = entries.count { $0["digest"] == nil }
                    guard late == 0 || late == entries.count else { return (400, Data()) }
                    if late > 0, advertised[sender, default: 0] < 2 { return (409, Data()) }
                    guard open.count < 2 else { return (429, Data()) }
                    upload = UUID().relayID
                    open.insert(upload)
                    reservations[upload] = data
                    reservation = data
                }
                if faults.remove("reserve") != nil { throw URLError(.timedOut) }
            } else {
                let action = onStatus
                onStatus = nil
                try await action?()
            }
            let target = body["uploadID"] as? String ?? upload
            let reserved = try XCTUnwrap(reservations[target])
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: reserved) as? Object)
            let scope = request["batch"] as? Object ?? request["story"] as? Object ?? request
            let expires = try XCTUnwrap(scope["expiresAt"] as? Int64)
            let manifest = try XCTUnwrap(request["manifest"] as? Object)
            let all = try XCTUnwrap(manifest["parts"] as? [Object])
            let missing = all.indices.filter { parts[target]?[$0] == nil }
            return try json(["uploadID": target, "deadline": expires - 120_000, "missing": missing])
        case "video-commit":
            commits.append(data)
            if faults.remove("stale") != nil { return (409, Data()) }
            if faults.remove("quota") != nil { return (429, Data()) }
            if faults.remove("lostCommit") != nil { throw URLError(.timedOut) }
            let target = try XCTUnwrap(body["uploadID"] as? String)
            guard try matches(XCTUnwrap(reservations[target]), body, sender: sender),
                  try accepted[target].map({ try repeats($0, body) }) != false else { return (409, Data()) }
            accepted[target] = accepted[target] ?? data
            let action = onCommit
            onCommit = nil
            try await action?()
            open.remove(target)
            admitted.insert(target)
            let deliveries = try XCTUnwrap(body["deliveries"] as? [Object])
            var results: [Object] = []
            for (index, var delivery) in deliveries.enumerated() {
                let key = try XCTUnwrap(delivery["deliveryID"] as? String)
                let recipient = try XCTUnwrap(delivery["recipient"] as? String)
                let delayed = (index == 1 && faults.remove("partial") != nil)
                    || faults.remove("partial-" + recipient) != nil
                let status = delayed ? 429 : refusals[recipient] ?? 204
                results.append(["deliveryID": key, "status": status])
                guard status == 204, !acks.contains(key) else { continue }
                delivery["sender"] = sender
                delivery["expiresAt"] = try XCTUnwrap(delivery["expiresAt"] as? Int64) - 120_000
                if var receipt = body["batch"] as? Object {
                    let entries = try XCTUnwrap(receipt.removeValue(forKey: "entries") as? [Object])
                    XCTAssertEqual(entries[index]["deliveryID"] as? String, key)
                    receipt.merge(entries[index]) { _, value in value }
                    delivery["group"] = receipt
                }
                messages[key] = delivery
                delivered[key] = parts[target]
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
            let entries = messages.values.filter {
                $0["recipient"] as? String == sender && !withheld.contains($0["deliveryID"] as? String ?? "")
            }.map {
                var row = $0.filter { ["deliveryID", "sender", "expiresAt"].contains($0.key) }
                row["hasAttachment"] = $0["attachmentID"] != nil || $0["videoManifest"] != nil
                return row
            }
            return try json(["entries": entries])
        case "fetch":
            fetches += 1
            let action = onFetch
            onFetch = nil
            try await action?()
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

    private func connected(_ phone: GroupPhone, to mailbox: VideoMailbox? = nil) throws -> GroupPhone {
        let mail = mailbox ?? mail
        let relay = try Relay(base: phone.relay.base) { try await mail.respond($0) }
        return GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault, relay: relay)
    }

    private func setup(_ mailbox: VideoMailbox? = nil) async throws -> (GroupPhone, GroupPhone, GroupPhone) {
        let (a, b, c, _) = try await (mailbox ?? mail).groups.phones(namespaces)
        return try (connected(a, to: mailbox), connected(b, to: mailbox), connected(c, to: mailbox))
    }

    private func seal(_ phone: GroupPhone, twoParts: Bool = false) throws -> SealedVideo {
        try seal(phone, count: twoParts ? 4_194_277 : 29)
    }

    private func seal(_ phone: GroupPhone, count: Int) throws -> SealedVideo {
        let files = try phone.vault.videoFiles
        let bytes = Data(repeating: 7, count: count)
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
        try await requester.syncPart()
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

    func testRejectedReceiptFailsDirectVideoEvenDuringBackoffButNotTheirGroups() async throws {
        let (owner, issuer, requester) = try await setup()
        let group = try await owner.service.create(title: "Club", peers: [issuer.id, requester.id])
        try await issuer.service.refresh()
        try await requester.service.refresh()
        _ = try await pendingReceipt(issuer: issuer, requester: requester)
        let direct = try await send(requester, to: issuer)
        let clip = try seal(requester)
        let roster = try await requester.state().audience(for: group)
        _ = try await requester.exchange.sendVideo(clip, draft: draft, to: .group(group), playback: .once,
                                                     retention: .replay, expectedPolicy: nil, audience: roster)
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
        XCTAssertNil(failed.videoOutbox[direct.assetID])
        XCTAssertNil(failed.videoAssets[direct.assetID])
        try await drain(requester)
        let sent = try await requester.state()
        XCTAssertEqual(sent.history[clip.assetID]?.progress?.sent, 2)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 1)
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
        XCTAssertNil(queued.video(for: original.assetID, in: .direct(b.id), now: Date()), "Nothing to view")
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
        try await assertNoKey(original, on: restart)
        try await b.syncPart()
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
        XCTAssertEqual(advertised, [a.id.relayID: 3, b.id.relayID: 3])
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

    // MARK: One sync for several parts

    func testAWholeVideoMovesInOneSync() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a, count: 2 * 4_194_276 + 1)
        XCTAssertEqual(clip.manifest.parts.count, 3)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .loop,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        var more = try await a.exchange.sync(now: Date())
        XCTAssertFalse(more)
        var lists = await mail.count("list")
        XCTAssertEqual(lists, 1)
        let (uploaded, commits) = await (mail.uploaded, mail.commits)
        XCTAssertEqual(uploaded, [0, 1, 2])
        XCTAssertEqual(commits.count, 1)
        let sent = try await a.state()
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)

        more = try await b.exchange.sync(now: Date())
        XCTAssertFalse(more)
        lists = await mail.count("list")
        XCTAssertEqual(lists, 2)
        let (reads, acks) = await (mail.reads, mail.acks)
        XCTAssertEqual(reads, [0, 1, 2])
        XCTAssertEqual(acks.count, 1)
        let received = try await b.state()
        XCTAssertEqual(received.videos.values.map(\.key), [clip.key])
    }

    func testASyncStopsBetweenPartsOnceItsTimeIsOver() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a, count: 2 * 4_194_276 + 1)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .loop,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        let short = Exchange(vault: a.vault, relay: a.relay, videoTime: .zero)
        for part in 0..<3 {
            let more = try await short.sync(now: Date())
            XCTAssertTrue(more)
            let uploaded = await mail.uploaded
            XCTAssertEqual(uploaded, Array(0...part))
        }
        let more = try await short.sync(now: Date())
        XCTAssertFalse(more)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 1)
    }

    /// Someone leaves Mirage in the middle of a part. Nothing failed, so the video goes on as soon as they are back.
    func testLeavingDuringAnUploadIsNoFailedTry() async throws {
        let (a, b, _) = try await setup(), start = Date()
        let clip = try await send(a, to: b, twoParts: true)
        func upload() async throws -> VideoSend {
            let state = try await a.state()
            return try XCTUnwrap(state.videoOutbox[clip.assetID])
        }
        try await a.syncPart(now: start)
        for left in 1...2 {
            await mail.interceptPart { try await Task.sleep(for: .seconds(60)) }
            let syncing = Task { try await a.sync(now: start) }
            let deadline = ContinuousClock.now + .seconds(10)
            while await mail.uploaded.count == left, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            syncing.cancel()
            let result = await syncing.result
            XCTAssertThrowsError(try result.get())
            let send = try await upload()
            XCTAssertFalse(send.submitted)
            XCTAssertEqual(send.retry, VideoRetry(), "Left \(left) times")
            XCTAssertEqual(UploadState(send, clip.manifest), .sending(clip.manifest.fraction(of: clip.manifest.parts[0].size)))
        }
        // A part that was lost does count.
        await mail.interceptPart { throw URLError(.timedOut) }
        do { try await a.sync(now: start); XCTFail("Expected a lost part") } catch URLError.timedOut {}
        let send = try await upload()
        XCTAssertNotEqual(send.retry, VideoRetry())
        XCTAssertEqual(UploadState(send, clip.manifest), .paused)
        try await drain(a, now: start + 90)
        let uploaded = await mail.uploaded, state = try await a.state()
        XCTAssertEqual(uploaded, [0, 1, 1, 1, 1])
        XCTAssertEqual(state.history[clip.assetID]?.status, .sent)
    }

    func testAnAnsweredCountIsNotAskedForAgainWhenTheLastResortBundleFails() async throws {
        let (a, _, _) = try await setup()
        let exchange = a.exchange, start = Date()
        await mail.groups.answerLastResort(with: 500)
        for wait in [0.0, 1, 60] {
            do { _ = try await exchange.sync(now: start + wait); XCTFail("It failed") } catch Relay.Failure.status(500) {}
            let counts = await mail.count("count")
            XCTAssertEqual(counts, 1, "After \(wait) seconds")
        }
        await mail.groups.answerLastResort(with: nil)
        try await exchange.sync(now: start + 61)
        let bodies = await mail.groups.bundles.publications, offered = await mail.groups.bundles.lastResort(of: a.id)
        XCTAssertEqual(bodies.count, 4)
        XCTAssertEqual(Set(bodies).count, 1, "The same bundle each time")
        XCTAssertNotNil(offered)
    }

    /// Neither changes by itself, or because of what this phone sends. Someone new, or new keys, are a reason to
    /// ask again.
    func testKeysAndCapabilitiesAreAskedAboutNowAndThen() async throws {
        let (a, b, _) = try await setup()
        let exchange = a.exchange, start = Date()
        func asked(_ after: TimeInterval) async throws -> [Int] {
            let before = await [mail.count("count"), mail.count("video-capability")]
            _ = try await exchange.sync(now: start + after)
            let now = await [mail.count("count"), mail.count("video-capability")]
            return zip(now, before).map { $0 - $1 }
        }
        // The phones of these tests know nothing about each other's Mirage yet.
        try await b.sync(now: start)
        var first = try await asked(0)
        XCTAssertEqual(first[0], 1)
        XCTAssertGreaterThan(first[1], 0)
        first = try await asked(0.5)
        XCTAssertEqual(first, [1, 0], "Its first last-resort bundle has gone out, after the count")
        for wait in [1.0, 60, 290] {
            first = try await asked(wait)
            XCTAssertEqual(first, [0, 0], "After \(wait) seconds")
        }
        _ = try await exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        var sent = await mail.count("send")
        first = try await asked(291)
        XCTAssertEqual(first, [0, 0], "With a text")
        var sends = await mail.count("send")
        XCTAssertEqual(sends, sent + 1)
        try await b.sync(now: start + 291)
        _ = try await b.exchange.sendText("Hi", to: a.id, expectedPolicy: .initial)
        try await b.sync(now: start + 292)
        sent = await mail.count("send")
        for wait in [293.0, 294] {
            first = try await asked(wait)
            XCTAssertEqual(first, [0, 0], "With a receipt, and after it")
        }
        sends = await mail.count("send")
        XCTAssertEqual(sends, sent + 1, "The receipt for their text")
        first = try await asked(301)
        XCTAssertEqual(first[0], 1)
        XCTAssertGreaterThan(first[1], 0)
        first = try await asked(302)
        XCTAssertEqual(first, [0, 0], "Nothing was found, which is an answer too")

        // New keys that went out may mean that others are gone.
        let before = await mail.count("publish")
        try await a.vault.transaction { state in
            let engine = SignalEngine(id: a.id, records: state.records, pins: [:])
            state.account?.pending = [try engine.bootstrap()]
            state.records = try engine.records()
        }
        first = try await asked(303)
        let published = await mail.count("publish")
        XCTAssertEqual(published, before + 1)
        XCTAssertEqual(first[0], 0)
        XCTAssertGreaterThan(first[1], 0)
        first = try await asked(304)
        XCTAssertEqual(first, [1, 0])
        first = try await asked(305)
        XCTAssertEqual(first, [0, 0])
        // This phone's clock went back.
        first = try await asked(-3_600)
        XCTAssertEqual(first[0], 1)
        XCTAssertGreaterThan(first[1], 0)

        // What failed is asked again.
        await mail.fail("offline")
        do { _ = try await exchange.sync(now: start + 400); XCTFail("Offline") } catch URLError.notConnectedToInternet {}
        await mail.restore("offline")
        first = try await asked(401)
        XCTAssertEqual(first[0], 1)
        XCTAssertGreaterThan(first[1], 0)

        try await a.vault.transaction { state in
            let card = Card(id: UUID(), identityKey: b.card.identityKey)
            state.contacts[card.id] = Contact(card: card, isFriend: true, localVerified: true, remoteVerified: true)
        }
        first = try await asked(402)
        XCTAssertEqual(first[0], 0)
        XCTAssertGreaterThan(first[1], 0, "A new friend")
    }

    /// Each try can take until it times out, and the video would wait for it.
    func testAReceiptThatFailsIsTriedOnceWhileAVideoMoves() async throws {
        let (a, b, _) = try await setup()
        _ = try await a.exchange.sendText("Hi", to: b.id, expectedPolicy: .initial)
        try await drain(a)
        try await drain(b)
        let start = Date()
        for (index, count) in [29, 2 * 4_194_276 + 1].enumerated() {
            _ = try await a.exchange.sendVideo(seal(a, count: count), draft: draft, to: .direct(b.id), playback: .loop,
                                               retention: .saved, expectedPolicy: .initial, audience: nil)
            try await drain(a, now: start + Double(index))
        }
        let tries = Mutex(0), fails = Mutex(true)
        let relay = try Relay(base: b.relay.base) { [mail] request in
            guard request.url?.lastPathComponent == "send" else { return try await mail.respond(request) }
            tries.withLock { $0 += 1 }
            return fails.withLock { $0 } ? (500, Data()) : try await mail.respond(request)
        }
        let exchange = Exchange(vault: b.vault, relay: relay)
        var more = try await exchange.sync(now: start + 2)
        XCTAssertFalse(more)
        let reads = await mail.reads
        XCTAssertEqual(reads, [0, 0, 1, 2], "The receipt for the first one waits while the second one loads")
        XCTAssertEqual(tries.withLock { $0 }, 1)
        var state = try await b.state()
        XCTAssertEqual(state.videos.count, 2)
        XCTAssertEqual(state.pendingMarks?.isEmpty, false)

        fails.withLock { $0 = false }
        more = try await exchange.sync(now: start + 3)
        XCTAssertFalse(more)
        state = try await b.state()
        XCTAssertEqual(state.pendingMarks?.isEmpty, true, "It goes with a later sync")
    }

    // MARK: Long uploads

    private struct Upload {
        let relay: ClipRelay
        let a: GroupPhone
        let b: GroupPhone
        let c: GroupPhone
        let clip: SealedVideo
        let group: UUID?
        let start: Date
    }

    /// Longer than these tests take. No wait is more than five minutes, unless the clock was wrong.
    private var later: Int64 { Int64(Date().timeIntervalSince1970 * 1000) + 290_000 }

    /// Only the first part of A's temporary two-part clip is up, and the rest is stuck.
    private func uploading(inGroup: Bool = false) async throws -> Upload {
        let relay = ClipRelay()
        let all = try await pair(relay)
        let (a, b, c) = (all[0], all[1], all[2])
        var roster: GroupAudience?
        if inGroup {
            let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
            roster = try await a.state().audience(for: id)
        }
        let clip = try seal(a, twoParts: true), start = Date()
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: roster.map { .group($0.id) } ?? .direct(b.id),
                                           playback: .loop, retention: .replay, expectedPolicy: nil, audience: roster)
        try await a.syncPart(now: start)
        try await stall(a, until: later)
        let uploaded = await relay.clips.uploaded
        XCTAssertEqual(uploaded, [0])
        return Upload(relay: relay, a: a, b: b, c: c, clip: clip, group: roster?.id, start: start)
    }

    private func stall(_ a: GroupPhone, until after: Int64) async throws {
        try await a.vault.transaction { state in
            for id in state.videoOutbox.keys { state.videoOutbox[id]?.retry.after = after }
        }
    }

    private func relaunched(_ phone: GroupPhone) throws -> GroupPhone {
        let vault = try Vault(namespace: phone.namespace)
        return GroupPhone(namespace: phone.namespace, card: phone.card, vault: vault, relay: phone.relay)
    }

    private func holdsKey(_ clip: SealedVideo, on phone: GroupPhone) async throws -> Bool {
        let state = try await phone.state()
        // Descriptors keep the raw key. Look for its text form too.
        let bytes = try PropertyListEncoder().encode(state)
        return bytes.range(of: clip.key) != nil || bytes.range(of: Data(clip.key.base64EncodedString().utf8)) != nil
    }

    private func assertNoKey(_ clip: SealedVideo, on phone: GroupPhone, _ name: String = "") async throws {
        let held = try await holdsKey(clip, on: phone)
        XCTAssertFalse(held, "The key is still here: " + name)
    }

    func testVideoOutlivesAConversationDuringItsUpload() async throws {
        try await checkConversationDuringUpload(inGroup: false)
    }

    func testGroupVideoOutlivesAConversationDuringItsUpload() async throws {
        try await checkConversationDuringUpload(inGroup: true)
    }

    private func checkConversationDuringUpload(inGroup: Bool) async throws {
        let upload = try await uploading(inGroup: inGroup)
        let (b, c, clip) = (upload.b, upload.c, upload.clip)
        try await talk(upload.a, b, rounds: 5)
        let a = try relaunched(upload.a)
        try await talk(a, b, rounds: 6)
        let waiting = try await a.state()
        let held = try await holdsKey(clip, on: a)
        XCTAssertTrue(held)
        XCTAssertTrue(waiting.videos.isEmpty)
        XCTAssertNil(waiting.video(for: clip.assetID, in: upload.group.map { .group($0) } ?? .direct(b.id), now: Date()))
        try await stall(a, until: 0)
        try await drain(a)
        let sent = try await a.state()
        XCTAssertEqual(sent.history[clip.assetID]?.status, .sent)
        XCTAssertTrue(sent.videoOutbox.isEmpty)
        try await assertNoKey(clip, on: a)
        for phone in inGroup ? [b, c] : [b] {
            try await drain(phone)
            try await assertPlayable(clip, on: phone)
        }
        let commits = await upload.relay.clips.commits, uploaded = await upload.relay.clips.uploaded
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(uploaded, [0, 1])
    }

    // The relay may have admitted those exact packets, so a different one could never arrive.
    func testCommitWithoutAnAnswerIsResentUnchanged() async throws {
        for inGroup in [false, true] {
            for fault in ["commit", "lostCommit", "closed"] {
                let name = fault + (inGroup ? " group" : " direct")
                let upload = try await uploading(inGroup: inGroup)
                let (b, clip, relay, start) = (upload.b, upload.clip, upload.relay.clips, upload.start)
                var a = upload.a
                try await stall(a, until: 0)
                let snapshot = Mutex<LocalState?>(nil)
                if fault == "closed" {
                    await relay.interceptCommit { [a] in
                        let state = try await a.state()
                        snapshot.withLock { $0 = state }
                    }
                }
                await relay.fail(fault == "lostCommit" ? fault : "commit")
                do { try await drain(a, now: start); XCTFail(name) } catch URLError.timedOut {}
                if fault == "closed" {
                    // Mirage was closed before it could see any reply.
                    let sealed = try XCTUnwrap(snapshot.withLock { $0 })
                    XCTAssertEqual(sealed.videoOutbox[clip.assetID]?.submitted, true, name)
                    try await a.vault.transaction { $0 = sealed }
                } else {
                    try await assertNoKey(clip, on: a, name)
                }
                a = try relaunched(a)
                // It asks on every sync, however often it has failed.
                for wait in [3.0, 6, 9, 12] {
                    await relay.fail("lostCommit")
                    do { try await a.sync(now: start + wait); XCTFail(name) } catch URLError.timedOut {}
                    try await assertNoKey(clip, on: a, name)
                }
                // Even a refusal doesn't prove what happened to the first try.
                await relay.fail("quota")
                do { try await a.sync(now: start + 15); XCTFail(name) } catch Relay.Failure.status(429) {}
                try await a.sync(now: start + 40)
                try await drain(a, now: start + 80)
                let commits = await relay.commits
                XCTAssertEqual(commits.count, 7, name)
                XCTAssertEqual(Set(commits).count, 1, name)
                let sent = try await a.state()
                XCTAssertEqual(sent.history[clip.assetID]?.status, .sent, name)
                XCTAssertTrue(sent.videoOutbox.isEmpty, name)
                try await drain(b)
                try await assertPlayable(clip, on: b, name)
                try await tearDown()
            }
        }
    }

    // The conversation goes on while other videos move, so packets the relay may hold can't wait for them.
    func testFrozenPacketGoesBeforeAnEarlierDownload() async throws {
        let relay = ClipRelay(), start = Date()
        let all = try await pair(relay)
        let (a, b) = (all[0], all[1])
        try await talk(a, b, rounds: 1)
        let theirs = try await send(b, to: a, twoParts: true)
        let queued = try await b.state().videoOutbox[theirs.assetID]
        await relay.clips.withhold(try XCTUnwrap(queued?.copies.first?.deliveryID))
        try await drain(b)
        let ours = try await send(a, to: b, twoParts: true)
        await relay.clips.fail("lostCommit")
        do { try await drain(a, now: start); XCTFail("The commit was lost") } catch URLError.timedOut {}
        await relay.clips.release()
        try await a.syncPart(now: start + 5)
        let commits = await relay.clips.commits, reads = await relay.clips.reads
        XCTAssertEqual(commits.count, 3)
        XCTAssertEqual(commits[1], commits.last)
        XCTAssertEqual(reads.count, 1, "The download goes on in the same sync")
        let sent = try await a.state()
        XCTAssertEqual(sent.history[ours.assetID]?.status, .sent)
        try await drain(b)
        try await drain(a, now: start + 5)
        try await assertPlayable(ours, on: b)
        try await assertPlayable(theirs, on: a)
    }

    func testFrozenPacketGoesBeforeAnEarlierUpload() async throws {
        let (a, b, c) = try await setup()
        let start = Date()
        let older = try await send(a, to: b, twoParts: true)
        try await a.syncPart(now: start)
        try await stall(a, until: SyncTime(start + 10).milliseconds)
        let newer = try await send(a, to: c)
        await mail.fail("lostCommit")
        do { try await drain(a, now: start); XCTFail("The commit was lost") } catch URLError.timedOut {}
        // Losing the reply again doesn't stop the older one either.
        await mail.fail("lostCommit")
        let more = try await a.syncPart(now: start + 15)
        XCTAssertTrue(more)
        let repeated = await mail.commits, uploaded = await mail.uploaded
        XCTAssertEqual(repeated.count, 2)
        XCTAssertEqual(repeated.first, repeated.last)
        XCTAssertEqual(uploaded, [0, 0, 1])
        try await a.sync(now: start + 20)
        let commits = await mail.commits
        XCTAssertEqual(commits.count, 4)
        XCTAssertEqual(commits[2], commits.first)
        let sent = try await a.state()
        for clip in [older, newer] { XCTAssertEqual(sent.history[clip.assetID]?.status, .sent) }
        XCTAssertTrue(sent.videoOutbox.isEmpty)
    }

    /// This phone couldn't place its group at first, and its clock was ten hours ahead.
    func testAPutOffVideoIsTakenOnceTheClockIsSetBack() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        let queued = try await a.state()
        let delivery = try XCTUnwrap(queued.videoOutbox[clip.assetID]?.copies.first?.deliveryID)
        try await drain(a)
        let envelope = try await b.relay.authenticated(b.state().enrolled())
            .post(.fetch, ["deliveryID": delivery.relayID], as: Envelope.self)
        let ahead = Int64(Date().timeIntervalSince1970 * 1000) + 36_000_000
        try await b.vault.transaction {
            $0.putOff(.delivery(sender: a.id, id: delivery), until: envelope.expiresAt, now: ahead)
        }
        try await drain(b)
        let state = try await b.state()
        XCTAssertEqual(state.videos.count, 1)
    }

    // One full inbox can last for hours. Every sync asks again, once if it is full, but nothing else waits for it.
    func testBlockedCopiesAreRetriedWithoutHoldingUpOtherVideos() async throws {
        for (status, wait) in [(500, 5.0), (503, 5), (429, 15)] {
            let name = "\(status)", relay = ClipRelay(), start = Date()
            let all = try await pair(relay)
            let (a, b, c) = (all[0], all[1], all[2])
            try await talk(a, c, rounds: 1)
            let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
            let roster = try await a.state().audience(for: id)
            await relay.clips.refuse(b.id, with: status)
            let direct = try await send(a, to: b), group = try seal(a)
            _ = try await a.exchange.sendVideo(group, draft: draft, to: .group(id), playback: .once,
                                               retention: .replay, expectedPolicy: nil, audience: roster)
            try await drain(a, now: start)
            let ours = try await send(a, to: c, twoParts: true), theirs = try await send(c, to: a, twoParts: true)
            try await drain(c)
            for turn in 1...5 { try await a.sync(now: start + wait * Double(turn)) }
            let more = try await a.exchange.sync(now: start + wait * 6)
            XCTAssertFalse(more, "Only refused copies are left: " + name)
            let state = try await a.state()
            XCTAssertEqual(state.history[ours.assetID]?.status, .sent, name)
            XCTAssertEqual(Set(state.videoOutbox.keys), [direct.assetID, group.assetID], name)
            try await assertPlayable(theirs, on: a, name)
            let commits = await relay.clips.commits
            let tries = try Dictionary(grouping: commits) { data in
                let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                return try XCTUnwrap(body?["uploadID"] as? String)
            }
            XCTAssertEqual(tries.values.map(\.count).sorted(), status == 429 ? [1, 1, 4, 4] : [1, 1, 7, 7], name)
            XCTAssertTrue(tries.values.allSatisfy { Set($0).count == 1 }, name)
            await relay.clips.refuse(b.id, with: nil)
            try await drain(a, now: start + wait * 7)
            let sent = try await a.state()
            XCTAssertTrue(sent.videoOutbox.isEmpty, name)
            try await drain(b)
            let received = try await b.state()
            XCTAssertEqual(received.videos.count, 2, name)
            try await tearDown()
        }
    }

    // Each refused video costs two requests, and a text waits for the sync to finish.
    func testAFullInboxIsAskedOnceInEachPass() async throws {
        let relay = ClipRelay(), start = Date()
        let all = try await pair(relay)
        let (a, b, c) = (all[0], all[1], all[2])
        try await talk(a, c, rounds: 1)
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        await relay.clips.refuse(b.id, with: 429)
        await relay.clips.refuse(c.id, with: 503)
        // Queued a second apart, so the longest waiting is known.
        let first = try await send(a, to: b)
        try await drain(a, now: start)
        let second = try await send(a, to: b)
        try await drain(a, now: start + 1)
        let group = try seal(a)
        _ = try await a.exchange.sendVideo(group, draft: draft, to: .group(id), playback: .once,
                                           retention: .replay, expectedPolicy: nil, audience: roster)
        try await drain(a, now: start + 2)
        let other = try await send(a, to: c)
        try await drain(a, now: start + 3)

        func asked(at seconds: Double) async throws -> Set<UUID> {
            let before = await relay.clips.commits.count
            try await a.sync(now: start + seconds)
            let commits = await relay.clips.commits.dropFirst(before)
            let videos = try commits.map { data in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let copy = try XCTUnwrap((body["deliveries"] as? [[String: Any]])?.first)
                return try XCTUnwrap((copy["attachmentID"] as? String).flatMap(UUID.init))
            }
            XCTAssertEqual(Set(videos).count, videos.count)
            return Set(videos)
        }
        let (one, two, three, four) = (first.manifest.attachmentID, second.manifest.attachmentID,
                                       group.manifest.attachmentID, other.manifest.attachmentID)
        var pass = try await asked(at: 15)
        XCTAssertEqual(pass, [one, three, four], "The group and the other friend aren't held up")
        pass = try await asked(at: 30)
        XCTAssertEqual(pass, [two, three, four], "The one that was skipped goes first next time")
        await relay.clips.refuse(b.id, with: nil)
        await relay.clips.refuse(c.id, with: nil)
        try await drain(a, now: start + 45)
        let sent = try await a.state()
        XCTAssertTrue(sent.videoOutbox.isEmpty)
        for clip in [first, second, group, other] { XCTAssertEqual(sent.history[clip.assetID]?.status, .sent) }
    }

    func testRefusedCommitIsSealedAgainAfterItsWait() async throws {
        for inGroup in [false, true] {
            let name = inGroup ? "group" : "direct"
            let upload = try await uploading(inGroup: inGroup)
            let (a, b, clip, relay, start) = (upload.a, upload.b, upload.clip, upload.relay.clips, upload.start)
            try await stall(a, until: 0)
            await relay.fail("quota")
            do { try await drain(a, now: start); XCTFail(name) } catch Relay.Failure.status(429) {}
            let refused = try await a.state()
            XCTAssertEqual(refused.videoOutbox[clip.assetID]?.submitted, false, name)
            let held = try await holdsKey(clip, on: a)
            XCTAssertTrue(held, name)
            try await talk(a, b, now: start)
            try await drain(try relaunched(a), now: start + 65)
            let commits = await relay.commits
            XCTAssertEqual(commits.count, 2, name)
            XCTAssertNotEqual(commits.first, commits.last, name)
            let sent = try await a.state()
            XCTAssertEqual(sent.history[clip.assetID]?.status, .sent, name)
            try await assertNoKey(clip, on: a, name)
            try await drain(b)
            try await assertPlayable(clip, on: b, name)
            try await tearDown()
        }
    }

    func testKeyLeavesWithAnUploadThatEnds() async throws {
        for inGroup in [false, true] {
            for ending in ["suspended", "forgotten", "replaced", "expired", "refused", "removed", "left"] {
                guard inGroup || !["removed", "left"].contains(ending) else { continue }
                let name = ending + (inGroup ? " group" : " direct")
                let upload = try await uploading(inGroup: inGroup)
                let (a, b, c, clip, relay) = (upload.a, upload.b, upload.c, upload.clip, upload.relay.clips)
                var now = upload.start + 1
                let held = try await holdsKey(clip, on: a)
                XCTAssertTrue(held, name)
                switch ending {
                case "suspended": try await a.vault.transaction { $0.suspend(b.id) }
                case "forgotten": try await a.vault.transaction { $0.contacts[b.id] = nil }
                case "replaced":
                    try await a.vault.transaction { $0.account = Account(card: a.card, credential: Data([2]), pending: []) }
                case "expired": now = upload.start + 86_400
                case "refused":
                    try await stall(a, until: 0)
                    await relay.fail("stale")
                case "removed": try await a.service.remove(c.id, from: a.state().audience(for: XCTUnwrap(upload.group)))
                default:
                    try await c.service.refresh()
                    try await c.service.leave(XCTUnwrap(upload.group))
                }
                if ["suspended", "replaced"].contains(ending) { try await assertNoKey(clip, on: a, name + " at once") }
                // The rest go with the next sync, even while the upload waits to retry.
                try await drain(a, now: now)
                try await assertNoKey(clip, on: a, name)
                let ended = try await a.state()
                XCTAssertTrue(ended.videoOutbox.isEmpty && ended.videoAssets.isEmpty, name)
                XCTAssertEqual(ended.history[clip.assetID]?.status, .failed, name)
                try await drain(a, now: now + 1)
                let commits = await relay.commits, cancelled = await relay.cancellations
                XCTAssertEqual(commits.count, ending == "refused" ? 1 : 0, name)
                XCTAssertEqual(cancelled.count, ending == "expired" ? 0 : 1, name)
                for phone in [b, c] {
                    try await phone.sync()
                    let state = try await phone.state()
                    XCTAssertTrue(state.videos.isEmpty && state.videoInbox.isEmpty, name)
                }
                try await tearDown()
            }
        }
    }

    // Losing the reply to either request repeats it exactly. One person's full inbox keeps the packets, not the key.
    func testGroupReservationLeavesDigestsForTheCommit() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let start = Date()
        for fault in ["version2", "oldRelay"] {
            let clip = try seal(a)
            _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(id), playback: .once,
                                               retention: .replay, expectedPolicy: nil, audience: roster)
            // The relay accepts this reservation only once it knows that this phone has Build 7.
            await mail.fail(fault)
            do { try await a.sync(now: start); XCTFail(fault) } catch {}
            let waiting = try await a.state()
            XCTAssertEqual(waiting.history[clip.assetID]?.status, .queued, fault)
            XCTAssertNil(waiting.videoOutbox[clip.assetID]?.uploadID, fault)
            await mail.restore(fault)
            await mail.fail("reserve")
            do { try await a.sync(now: start + 5); XCTFail(fault) } catch URLError.timedOut {}
            await mail.fail("partial")
            try await drain(a, now: start + 30)
            let partial = try await a.state()
            XCTAssertEqual(partial.history[clip.assetID]?.progress?.queued, 1, fault)
            try await assertNoKey(clip, on: a, fault)
            try await drain(a, now: start + 120)
            let sent = try await a.state()
            XCTAssertEqual(sent.history[clip.assetID]?.status, .sent, fault)
            let reserves = await mail.reserves.suffix(2), commits = await mail.commits.suffix(2)
            XCTAssertEqual(reserves.first, reserves.last, fault)
            XCTAssertEqual(commits.first, commits.last, fault)
            for (data, digests) in [(reserves.first, 0), (commits.first, 2)] {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
                let entries = try XCTUnwrap((body["batch"] as? [String: Any])?["entries"] as? [[String: Any]])
                XCTAssertEqual(entries.count, 2, fault)
                XCTAssertEqual(entries.count { $0["digest"] != nil }, digests, fault)
            }
        }
        let reserves = await mail.reserves
        XCTAssertEqual(reserves.count, 4)
        for phone in [b, c] {
            try await drain(phone)
            let received = try await phone.state()
            XCTAssertEqual(received.videos.count, 2)
        }
    }

    // MARK: Unreadable messages

    // Anything Signal can't open is lost. It must not show Mirage as offline for the next day.
    func testRevokedAccountFailsAGroupVideoAtOnce() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(id), playback: .once,
                                           retention: .replay, expectedPolicy: nil, audience: roster)
        await mail.fail("revoked")
        try await drain(a)
        let state = try await a.state()
        XCTAssertEqual(state.history[clip.assetID]?.status, .failed)
        try await assertNoKey(clip, on: a)
        let reserves = await mail.reserves
        XCTAssertTrue(reserves.isEmpty)
    }

    func testUnreadableMessageIsReportedOnceAndHoldsNothingBack() async throws {
        for kind in ["text", "photo", "group"] {
            let relay = ClipRelay()
            let all = try await pair(relay)
            let (a, b, start) = (all[0], all[1], Date())
            var roster: GroupAudience?
            if kind == "group" {
                let id = try await a.service.create(title: "Group", peers: [b.id, all[2].id])
                roster = try await a.state().audience(for: id)
            }
            await relay.withholdNext(for: b.id)
            switch kind {
            case "text": _ = try await a.exchange.sendText("Lost", to: b.id, expectedPolicy: .initial)
            case "photo":
                let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
                    .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
                _ = try await a.exchange.send(PhotoCodec.prepare(image), to: b.id, seconds: nil, retention: .replay)
            default: _ = try await a.exchange.sendGroup(.text("Lost"), expected: XCTUnwrap(roster))
            }
            try await a.sync(now: start)
            try await talk(a, b, now: start)
            let withheld = await relay.withheld
            let lost = try XCTUnwrap(withheld.first)
            await relay.release()
            _ = try await a.exchange.sendText("Next", to: b.id, expectedPolicy: .initial)
            try await a.sync(now: start)
            var reports = 0
            for wait in [0.0, 1, 90, 400, 80_000] {
                let phone = try relaunched(b)
                do { try await phone.sync(now: start + wait) } catch { reports += 1 }
                let state = try await phone.state()
                XCTAssertTrue(state.history.values.contains { $0.content == .text("Next") }, kind)
            }
            XCTAssertEqual(reports, 1, kind)
            let fetches = await relay.fetches, acks = await relay.acks
            XCTAssertEqual(fetches.count { $0 == lost }, 1, kind)
            XCTAssertFalse(acks.contains(lost), kind)

            // Sending it again uses a new delivery.
            if let roster { _ = try await a.exchange.sendGroup(.text("Again"), expected: roster) }
            else { _ = try await a.exchange.sendText("Again", to: b.id, expectedPolicy: .initial) }
            try await a.sync(now: start)
            try await b.sync(now: start + 401)
            let final = try await b.state()
            XCTAssertTrue(final.history.values.contains { $0.content == .text("Again") }, kind)
            XCTAssertEqual(final.history.count, 22, kind)
            try await b.sync(now: start + 86_500)
            let expired = try await b.state()
            XCTAssertTrue(expired.videoRejections.isEmpty, kind)
            try await tearDown()
        }
    }

    // The message is fine. This phone's own records are not.
    func testDamagedSessionDoesNotCostAMessage() async throws {
        let relay = ClipRelay()
        let all = try await pair(relay)
        let (a, b) = (all[0], all[1])
        try await talk(a, b, rounds: 1)
        let intact = try await b.state().records
        let damaged = try intact.damaged()
        try await b.vault.transaction { $0.records = damaged }
        _ = try await a.exchange.sendText("Next", to: b.id, expectedPolicy: .initial)
        try await a.sync()
        for _ in 0..<2 { do { try await b.sync(); XCTFail("Damaged") } catch {} }
        try await b.vault.transaction { $0.records = intact }
        try await b.sync()
        let state = try await b.state()
        XCTAssertTrue(state.history.values.contains { $0.content == .text("Next") })
    }

    // MARK: Video while another step fails

    /// Whether the app showed that it was offline as each sync listed the inbox, and what was refused.
    @MainActor
    private final class SyncLog {
        weak var session: Session?
        var offline: [Bool] = []
        var refused: [String] = []

        func list() {
            offline.append(session?.offline == true)
            if offline.count == 20 { session?.syncing?.cancel() } // It would never end.
        }
    }

    /// The app on this phone, without its regular sync. The relay refuses everything sent to these routes.
    private func open(_ phone: GroupPhone, relay: ClipRelay, refusing routes: Set<String>,
                      videoTime: Duration) async throws -> (Session, SyncLog) {
        let log = SyncLog()
        let link = try Relay(base: phone.relay.base) { request in
            let route = request.url?.lastPathComponent ?? ""
            if route == "list" { await log.list() }
            guard !routes.contains(route) else {
                await MainActor.run { log.refused.append(route) }
                return (429, Data())
            }
            return try await relay.respond(request)
        }
        let session = Session(vault: phone.vault, relay: link, camera: Camera(), videoTime: videoTime)
        log.session = session
        session.active = true
        await session.refresh()
        return (session, log)
    }

    private func syncOnce(_ session: Session) async throws {
        session.sync()
        try await XCTUnwrap(session.syncing).value
    }

    func testVideoMovesWithoutWaitingWhileATextIsRefused() async throws {
        try await moveVideo(refusing: "send")
    }

    func testVideoMovesWithoutWaitingWhileAnotherStepFailsEverySync() async throws {
        try await moveVideo(refusing: "count")
    }

    private func moveVideo(refusing route: String) async throws {
        for (uploading, short) in [(false, true), (true, true), (false, false), (true, false)] {
            let name = "uploading \(uploading), one part each time \(short)"
            let relay = ClipRelay()
            let all = try await pair(relay)
            let (a, b) = (all[0], all[1])
            try await talk(a, b, rounds: 1)
            let clip = try seal(a, count: 2 * 4_194_276 + 1)
            XCTAssertEqual(clip.manifest.parts.count, 3)
            _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .loop,
                                               retention: .saved, expectedPolicy: .initial, audience: nil)
            if !uploading { try await drain(a) }
            let (phone, peer) = uploading ? (a, b) : (b, a)
            let (session, log) = try await open(phone, relay: relay, refusing: [route],
                                                videoTime: short ? .zero : .seconds(20))
            defer { session.setActive(false) }
            let text = try await phone.exchange.sendText("Hello", to: peer.id, expectedPolicy: .initial)
            try await syncOnce(session)

            // One part each time, and then the commit, if a sync has no time for more. A text that finds a full
            // inbox waits, and nothing is wrong with the connection. The first sync finds out about anything else.
            let fails = route != "send"
            XCTAssertEqual(log.offline, [false] + Array(repeating: fails, count: !short ? 0 : uploading ? 3 : 2), name)
            XCTAssertEqual(log.refused.count, fails ? log.offline.count : 1, name)
            XCTAssertEqual(session.offline, fails, name)
            let state = try await phone.state()
            XCTAssertEqual(state.statuses[text]?.status, fails ? .sent : .queued, name)
            if uploading {
                XCTAssertEqual(state.history[clip.assetID]?.status, .sent)
                let (parts, commits) = await (relay.clips.uploaded, relay.clips.commits)
                XCTAssertEqual(parts, [0, 1, 2])
                XCTAssertEqual(commits.count, 1)
            } else {
                XCTAssertEqual(state.videos.values.map(\.key), [clip.key])
                let parts = await relay.clips.reads
                XCTAssertEqual(parts, [0, 1, 2])
            }
            session.setActive(false)
            try await tearDown()
        }
    }

    func testAFailedSyncIsTriedAgainAtOnceOnlyForVideoThatCanMove() async throws {
        enum Case: CaseIterable { case noVideo, partRefused, cancellationsRefused, timeUp }
        for (test, short) in Case.allCases.flatMap({ [($0, true), ($0, false)] }) {
            let relay = ClipRelay()
            let all = try await pair(relay)
            let (a, b) = (all[0], all[1])
            try await talk(a, b, rounds: 1)
            if test == .partRefused || test == .timeUp {
                let clip = try seal(a, twoParts: true)
                _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .loop,
                                                   retention: .saved, expectedPolicy: .initial, audience: nil)
                try await drain(a)
            }
            var routes: Set = ["count", "send", "video-cancel"]
            if test == .partRefused { routes.insert("video-read") }
            let (session, log) = try await open(b, relay: relay, refusing: routes, videoTime: short ? .zero : .seconds(20))
            defer { session.setActive(false) }
            _ = try await b.exchange.sendText("Refused", to: a.id, expectedPolicy: .initial)
            if test == .cancellationsRefused {
                let deadline = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000
                try await b.vault.transaction { state in
                    for _ in 0..<3 { state.videoCancellations[UUID()] = VideoCancellation(sender: b.card, deadline: deadline) }
                }
            }
            // The app is left, and iOS gives it no time.
            session.background = BackgroundTime { expired in
                expired()
                return {}
            }
            if test == .timeUp {
                await relay.clips.interceptRead {
                    await session.leave()
                    while await session.syncing != nil { try await Task.sleep(for: .milliseconds(5)) }
                }
            }
            try await syncOnce(session)
            // Each cancellation waits a minute after its own failure, so the next one is all that is left to do.
            XCTAssertEqual(log.offline.count, short && test == .cancellationsRefused ? 3 : 1, "\(test)")
            XCTAssertEqual(log.refused.count { $0 == "video-cancel" }, test == .cancellationsRefused ? 3 : 0, "\(test)")
            XCTAssertEqual(session.offline, test != .timeUp, "\(test)")
            session.setActive(false)
            try await tearDown()
        }
    }

    // MARK: Long downloads

    private struct Download {
        let relay: ClipRelay
        let a: GroupPhone
        let b: GroupPhone
        let clip: SealedVideo
        let id: UUID
        let delivery: UUID
        let group: UUID?
    }

    private func pair(_ relay: ClipRelay) async throws -> [GroupPhone] {
        let (first, second, third, _) = try await relay.clips.groups.phones(namespaces)
        return try [first, second, third].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { try await relay.respond($0) })
        }
    }

    /// A's saved two-part clip is sent, and B has only its first part.
    private func downloading(inGroup: Bool = false, olderAuthor: Bool = false, onBuild6: Bool = false) async throws -> Download {
        let relay = ClipRelay()
        let all = try await pair(relay)
        let (a, b) = (all[0], all[1])
        if olderAuthor { await relay.clips.downgrade(a.id) }
        var roster: GroupAudience?
        if inGroup {
            let id = try await a.service.create(title: "Group", peers: [b.id, all[2].id])
            roster = try await a.state().audience(for: id)
        }
        let clip = try seal(a, twoParts: true)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: roster.map { .group($0.id) } ?? .direct(b.id),
                                           playback: .loop, retention: .saved, expectedPolicy: .initial, audience: roster)
        if onBuild6 {
            _ = try await useBuild6Format(clip, on: a)
            // B learns which version A has now before the clip arrives.
            try await b.sync()
        }
        try await drain(a)
        try await b.syncPart()
        let partial = try await b.state()
        XCTAssertTrue(partial.history.isEmpty && partial.videos.isEmpty && partial.videoAssets.isEmpty)
        XCTAssertTrue(partial.receipts.isEmpty)
        let acks = await relay.acks
        XCTAssertTrue(acks.isEmpty)
        let (id, item) = try XCTUnwrap(partial.videoInbox.first)
        return Download(relay: relay, a: a, b: b, clip: clip, id: id, delivery: item.deliveryID, group: roster?.id)
    }

    /// Both people reply in turn, which replaces the session keys each time.
    private func talk(_ a: GroupPhone, _ b: GroupPhone, rounds: Int = 10, now: Date = Date()) async throws {
        for round in 1...rounds {
            for (sender, recipient) in [(a, b), (b, a)] {
                _ = try await sender.exchange.sendText("\(round)", to: recipient.id, expectedPolicy: .initial)
                try await sender.sync(now: now)
                try await recipient.sync(now: now)
            }
        }
    }

    private func pause(_ b: GroupPhone, until after: Int64) async throws {
        try await b.vault.transaction { state in
            for id in state.videoInbox.keys { state.videoInbox[id]?.retry.after = after }
        }
    }

    private func assertPlayable(_ clip: SealedVideo, on b: GroupPhone, _ name: String = "") async throws {
        let state = try await b.state()
        XCTAssertEqual(state.videos.count, 1, name)
        let (id, copy) = try XCTUnwrap(state.videos.first, name)
        let item = try XCTUnwrap(state.history[id], name)
        XCTAssertTrue(item.isUnread && state.canView(item), name)
        let video = SealedVideo(manifest: copy.manifest, key: copy.key, assetID: id)
        let size = 4_194_277
        let bytes = try VideoParts.read(0..<Int64(size), from: video, in: b.vault.videoFiles.committed)
        XCTAssertTrue(bytes == Data(repeating: 7, count: size), name)
        XCTAssertEqual(copy.key, clip.key, name)
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty && state.videoRejections.isEmpty, name)
    }

    private func assertDiscarded(_ download: Download, _ name: String) async throws {
        let state = try await download.b.state()
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty, name)
        XCTAssertTrue(state.videos.isEmpty && state.videoAssets.isEmpty && state.history.isEmpty, name)
        XCTAssertNil(try PropertyListEncoder().encode(state).range(of: download.clip.key), name)
        let parts = try download.b.vault.videoFiles.staging.appending(path: download.id.uuidString).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: parts), name)
    }

    func testVideoOutlivesAConversationWithItsAuthor() async throws {
        for inGroup in [false, true] {
            let download = try await downloading(inGroup: inGroup)
            let (a, relay) = (download.a, download.relay)
            var b = download.b
            let started = try await b.state()
            XCTAssertEqual(started.videoInbox[download.id]?.descriptor?.key, download.clip.key)
            try await pause(b, until: later)
            try await talk(a, b, rounds: 5)
            b = GroupPhone(namespace: b.namespace, card: b.card, vault: try Vault(namespace: b.namespace), relay: b.relay)
            try await talk(a, b, rounds: 6)
            let waiting = try await b.state()
            XCTAssertEqual(waiting.history.count, 22, "Every text, and no sign of the video")
            XCTAssertTrue(waiting.videos.isEmpty)
            try await pause(b, until: 0)
            try await drain(b)
            try await assertPlayable(download.clip, on: b)
            let fetches = await relay.fetches, acks = await relay.acks
            XCTAssertEqual(fetches.count { $0 == download.delivery.relayID }, 1)
            XCTAssertEqual(acks.count { $0 == download.delivery.relayID }, 1)
            try await tearDown()
        }
    }

    func testMarkedVideoIsSavableBeforeItsAuthorsVersionIsKnown() async throws {
        for inGroup in [false, true] {
            let download = try await downloading(inGroup: inGroup, olderAuthor: true), b = download.b
            try await drain(b)
            try await assertPlayable(download.clip, on: b)
            let state = try await b.state()
            let item = try XCTUnwrap(state.history.values.first)
            XCTAssertEqual(state.saveSupport(for: item, at: Date()), .ready, "group \(inGroup)")
            XCTAssertNotEqual(state.build7Peers?.contains(download.a.id), true, "group \(inGroup)")
            try await tearDown()
        }
    }

    func testBuild6ReadsMarkedVideosAsItAlwaysDid() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        for (retention, audience) in Retention.allCases.flatMap({ [($0, nil), ($0, roster)] }) {
            let clip = try seal(a), name = "\(retention) group \(audience != nil)"
            _ = try await a.exchange.sendVideo(clip, draft: draft, to: audience.map { .group($0.id) } ?? .direct(b.id),
                                               playback: .once, retention: retention, expectedPolicy: .initial, audience: audience)
            try await drain(a)
            let commits = await mail.commits
            let commit = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(commits.last)) as? [String: Any])
            let copy = try XCTUnwrap((commit["deliveries"] as? [[String: Any]])?.first { $0["recipient"] as? String == b.id.relayID })
            let envelope = try JSONDecoder().decode(Envelope.self, from: JSONSerialization.data(withJSONObject: copy))
            let engine = try await SignalEngine(id: b.id, records: b.state().records, pins: [a.id: a.card.identityKey])
            let payload = try engine.open(Packet(kind: envelope.kind, bytes: envelope.packet), from: a.id)
            try Build6.assertReads(payload, as: Build6.VideoDescriptor.self, marked: retention == .saved, name)
        }
        for request in await mail.requests { XCTAssertNil(request.range(of: Data("takesSaveNotices".utf8))) }
    }

    // Build 6 sealed a video when it was queued, so one that Build 7 finishes sending isn't marked either.
    func testVideoQueuedOnBuild6CanNeverBeSaved() async throws {
        for (inGroup, known) in [(false, true), (true, true), (false, false)] {
            let download = try await downloading(inGroup: inGroup, olderAuthor: !known, onBuild6: true), b = download.b
            try await b.vault.transaction { state in
                XCTAssertEqual(state.build7Peers?.contains(download.a.id) == true, known)
                // Earlier Build 7 commits noted on a download that its author's version was known.
                state = try state.rewritten { fields in
                    fields["envelope"] == nil ? fields : fields.merging(["authorHadBuild7": true]) { $1 }
                }
            }
            try await drain(b)
            try await assertPlayable(download.clip, on: b)
            var state = try await b.state()
            let item = try XCTUnwrap(state.history.values.first)
            XCTAssertEqual(state.saveSupport(for: item, at: Date()), known ? .sentBeforeUpdate : .needsUpdate, "group \(inGroup)")
            XCTAssertThrowsError(try state.prepareSaveNotice(for: item.id, now: Int64(Date().timeIntervalSince1970 * 1000)))
            try await tearDown()
        }
    }

    func testUnreadableDownloadIsNotBlamedOnANewerVideo() async throws {
        let download = try await downloading()
        let (a, b, id) = (download.a, download.b, download.id)
        try await pause(b, until: later)
        let newer = try await send(a, to: b, twoParts: true)
        try await drain(a)
        // The first packet was already opened, so it can't be opened again.
        await download.relay.clips.interceptFetch {
            try await b.vault.transaction { $0.videoInbox[id]?.descriptor = nil }
        }
        do { try await b.syncPart(); XCTFail("The first video is unreadable") } catch is UnreadablePacket {}
        let state = try await b.state()
        XCTAssertEqual(Array(state.videoRejections.keys), [.delivery(sender: a.id, id: download.delivery)])
        XCTAssertEqual(state.videoInbox.values.map(\.envelope.videoManifest), [newer.manifest])
    }

    func testFailedPartsDoNotNeedTheirPacketAgain() async throws {
        for fault in ["delay", "corrupt", "local"] {
            let download = try await downloading()
            let (a, b, relay) = (download.a, download.b, download.relay)
            let start = Date()
            if fault == "local" {
                let part = try b.vault.videoFiles.staging.appending(path: download.id.uuidString).appending(path: "0.part")
                try Data([1]).write(to: part)
            } else { await relay.clips.fail(fault) }
            do { try await b.sync(now: start); XCTFail(fault) } catch {}
            try await talk(a, b, now: start)
            try await drain(b, now: start + 90)
            try await assertPlayable(download.clip, on: b, fault)
            let fetches = await relay.fetches
            XCTAssertEqual(fetches.count { $0 == download.delivery.relayID }, 1, fault)
            let files = try FileManager.default.contentsOfDirectory(atPath: b.vault.videoFiles.staging.path)
            XCTAssertTrue(files.isEmpty, fault)
            try await tearDown()
        }
    }

    func testLosingTrustMidDownloadDiscardsTheVideoForGood() async throws {
        for change in ["suspended", "removed", "verified again"] {
            let download = try await downloading()
            let (a, b, relay) = (download.a, download.b, download.relay)
            let held = try await b.state()
            XCTAssertNotNil(try PropertyListEncoder().encode(held).range(of: download.clip.key), "The key can be found")
            try await b.vault.transaction { state in
                if change == "removed" { state.contacts[a.id] = nil } else { state.suspend(a.id) }
                if change == "verified again" {
                    state.contacts[a.id] = Contact(card: a.card, isFriend: true, localVerified: true, remoteVerified: true)
                }
            }
            // Nothing outlives the next sync, even while the download waits to retry.
            try await pause(b, until: later)
            for wait in [0.0, 90, 400] {
                try await b.sync(now: Date() + wait)
                try await assertDiscarded(download, change)
            }
            let acks = await relay.acks, reads = await relay.clips.reads
            XCTAssertTrue(acks.isEmpty, change)
            XCTAssertEqual(reads, [0], change)
            try await tearDown()
        }
    }

    func testExpiryAndAccountReplacementMidDownloadDiscardTheVideo() async throws {
        let download = try await downloading()
        let b = download.b
        let held = try await b.state()
        let expiry = try XCTUnwrap(held.videoInbox[download.id]).envelope.expiresAt
        var replaced = held
        replaced.account = Account(card: b.card, credential: Data([2]), pending: [])
        XCTAssertTrue(replaced.videoInbox.isEmpty && replaced.videoDownloads.isEmpty)
        var replenished = held
        replenished.account?.generation += 1
        XCTAssertEqual(replenished.videoInbox.count, 1)
        try await b.vault.transaction { state in
            let end = Date(timeIntervalSince1970: Double(expiry) / 1000)
            let next = try XCTUnwrap(state.sweepPhotos(at: end - 1))
            XCTAssertLessThanOrEqual(next, end)
            XCTAssertEqual(state.videoInbox.count, 1)
            _ = state.sweepPhotos(at: end)
        }
        try await assertDiscarded(download, "expired")
    }

    // Both were members when the relay admitted it. That membership is remembered for a day after leaving.
    func testLeavingMidDownloadKeepsOnlyAnAdmittedVideo() async throws {
        for remembered in [true, false] {
            let download = try await downloading(inGroup: true)
            let b = download.b, group = try XCTUnwrap(download.group)
            try await b.service.leave(group)
            if !remembered { try await b.vault.transaction { $0.groups[group]?.previous = [] } }
            try await drain(b)
            if remembered { try await assertPlayable(download.clip, on: b) }
            else { try await assertDiscarded(download, "left") }
            try await tearDown()
        }
    }

    // The refresh at the start of a sync can't speak for a group rejoined while a part is read.
    func testRosterThatIsNotReadyMidDownloadOnlyDelaysTheVideo() async throws {
        let download = try await downloading(inGroup: true)
        let b = download.b, group = try XCTUnwrap(download.group)
        let joined = try await b.state().groups[group]
        try await b.service.leave(group)
        await download.relay.clips.interceptRead { try await b.vault.transaction { $0.groups[group] = joined } }
        try await b.sync()
        let waiting = try await b.state()
        XCTAssertEqual(waiting.videoInbox[download.id]?.descriptor?.key, download.clip.key)
        XCTAssertTrue(waiting.history.isEmpty && waiting.videoRejections.isEmpty)
        try await drain(b)
        try await assertPlayable(download.clip, on: b)
    }

    func testVideoSentTwiceArrivesOnce() async throws {
        let download = try await downloading()
        let (a, b, clip) = (download.a, download.b, download.clip)
        let copy = try await a.vault.transaction { state in
            var descriptor = try XCTUnwrap(state.videos[clip.assetID])
            descriptor.deliveryID = UUID()
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            let packet = try engine.seal(JSONEncoder().encode(descriptor), to: b.id)
            state.records = try engine.records()
            return Envelope(deliveryID: descriptor.deliveryID.relayID, recipient: b.id.relayID,
                            expiresAt: descriptor.expiresAt, kind: packet.kind, packet: packet.bytes,
                            attachmentID: clip.manifest.attachmentID.relayID, ciphertext: nil,
                            sender: a.id.relayID, videoManifest: clip.manifest)
        }
        try await download.relay.clips.redeliver(copy)
        try await drain(b)
        try await assertPlayable(clip, on: b)
        let state = try await b.state()
        XCTAssertEqual(state.history.count, 1)
        let acks = await download.relay.acks
        XCTAssertEqual(acks.sorted(), [download.delivery.relayID, copy.deliveryID].sorted())
    }

    func testVideoWaitingForConfirmationIsNotOpened() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b, twoParts: true)
        try await drain(a)
        try await b.vault.transaction { $0.contacts[a.id]?.remoteVerified = false }
        try await b.sync()
        let waiting = try await b.state()
        XCTAssertTrue(waiting.videoInbox.isEmpty && waiting.videoRejections.isEmpty)
        try await b.vault.transaction { $0.contacts[a.id]?.remoteVerified = true }
        try await drain(b)
        try await assertPlayable(clip, on: b)
    }

    // Build 6 stored only the sealed packet and opened it after the last part.
    func testDownloadLeftByBuild6FinishesOrEndsQuietly() async throws {
        for readable in [true, false] {
            let relay = ClipRelay()
            let all = try await pair(relay)
            let (a, b) = (all[0], all[1])
            let clip = try await send(a, to: b, twoParts: true)
            try await drain(a)
            let sealed = try await b.state().records
            let start = Date()
            try await b.syncPart(now: start)
            let (id, item) = try await b.vault.transaction { state in
                let (id, item) = try XCTUnwrap(state.videoInbox.first)
                let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))
                var fields = try XCTUnwrap(json as? [String: Any])
                fields.removeValue(forKey: "descriptor")
                let old = try JSONDecoder().decode(VideoReceive.self, from: JSONSerialization.data(withJSONObject: fields))
                state.videoInbox[id] = readable ? old : nil
                state.records = sealed
                return (id, old)
            }
            if readable {
                try await drain(b)
                try await assertPlayable(clip, on: b)
            } else {
                // The conversation ran on while the packet stayed sealed.
                await relay.clips.withhold(item.deliveryID)
                try await talk(a, b, now: start)
                await relay.clips.release()
                try await b.vault.transaction { $0.videoInbox[id] = item }
                for wait in [1.0, 90, 400, 900] { try await b.sync(now: start + wait) }
                let ended = try await b.state()
                XCTAssertTrue(ended.videoInbox.isEmpty && ended.videoDownloads.isEmpty && ended.videos.isEmpty)
                XCTAssertEqual(ended.history.count, 20)
                try await talk(a, b, rounds: 1, now: start + 901)
            }
            try await tearDown()
        }
    }

    // A never heard that its video was admitted, so B's receipt has to wait for that answer.
    func testOpenReceiptOutlivesAConversationWhileTheUploadIsUncertain() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        let start = Date()
        await mail.fail("commit")
        do { try await drain(a, now: start); XCTFail("Lost commit") } catch URLError.timedOut {}
        try await drain(b)
        try await b.vault.transaction { state in
            let id = try XCTUnwrap(state.videos.keys.first)
            _ = try state.consumeVideo(id, in: .direct(a.id), now: Date())
            state.noteSnapDisplayed(id, at: Date())
        }
        try await b.sync()
        try await talk(a, b, now: start)
        let waiting = try await a.state()
        XCTAssertEqual(waiting.history[clip.assetID]?.status, .queued)
        XCTAssertEqual(waiting.history[clip.assetID]?.openedCount, 0)
        try await drain(a, now: start + 60)
        try await a.sync(now: start + 61)
        let settled = try await a.state()
        XCTAssertEqual(settled.history[clip.assetID]?.status, .sent)
        XCTAssertEqual(settled.history[clip.assetID]?.openedBy, [b.id])
        XCTAssertNil(settled.history[clip.assetID]?.openTargets?[b.id])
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
        try await drain(a) // Both receipts, so that only the video is left to close.
        _ = try await send(b, to: a)
        try await drain(b)
        let closed = try await mail.closeOnFetch()
        let healthy = try await send(c, to: a, twoParts: true)
        try await drain(c)
        let more = try await a.syncPart()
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
        await session.sendVideo(playback: .once, retention: .replay, to: .direct(b.id), audience: nil, policy: nil)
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
            _ = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil, needs: .video)
            XCTFail("The capability response belongs to the previous account")
        } catch Pairing.Failure.identityChanged {}
    }

    func testCredentialReplacementAfterPreflightPreventsPublication() async throws {
        let (a, b, _) = try await setup()
        let review = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil, needs: .video)
        let clip = try seal(a)
        try await a.vault.transaction { $0.account = Account(card: a.card, credential: Data([2]), pending: []) }
        do {
            _ = try await a.exchange.sendVideo(clip, draft: draft, reviewed: review, playback: .once,
                                               retention: .replay, expectedPolicy: nil)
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
        let review = try await a.exchange.preflightVideo(to: .direct(b.id), audience: nil, needs: .video)
        let clip = try seal(a)
        try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = false }
        try await a.vault.transaction { $0.contacts[b.id]?.remoteVerified = true }
        do {
            _ = try await a.exchange.sendVideo(clip, draft: draft, reviewed: review, playback: .once,
                                               retention: .replay, expectedPolicy: nil)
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
        try await drain(b) // The receipt.
        let before = try await b.state(), earlier = await mail.acks.count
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
        try await b.sync()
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
        XCTAssertEqual(acks.count, earlier + 1)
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

    private let long = VideoMetadata(quality: .hd30, durationMS: 90_000, hasAudio: true)

    // The relay cannot see the format, so it cannot refuse 64 parts or fewer.
    func testQueuedLongVideoChecksRecipientsAgainBeforeReserving() async throws {
        let (a, b, c) = try await setup()
        let group = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: group)
        for (thread, audience) in [(ConversationID.direct(b.id), nil), (.group(group), roster)] {
            let clip = try seal(a)
            _ = try await a.exchange.sendVideo(clip, draft: long, to: thread, playback: .once, retention: .replay,
                                               expectedPolicy: nil, audience: audience)
            await mail.downgrade(b.id)
            let restarted = GroupPhone(namespace: a.namespace, card: a.card, vault: try Vault(namespace: a.namespace), relay: a.relay)
            try await drain(restarted)
            let state = try await restarted.state()
            XCTAssertEqual(state.history[clip.assetID]?.status, .failed)
            XCTAssertTrue(state.videoOutbox.isEmpty && state.videoAssets.isEmpty)
            await mail.upgrade(b.id)
        }
        let reservation = await mail.reservation
        XCTAssertNil(reservation)
    }

    func testLongVideoResumesAfterItsFailedCheckAndArrives() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: long, to: .direct(b.id), playback: .once, retention: .replay,
                                           expectedPolicy: nil, audience: nil)
        await mail.fail("offline")
        do { try await a.sync(); XCTFail("Offline") } catch URLError.notConnectedToInternet {}
        await mail.restore("offline")
        try await drain(a, now: Date() + 90)
        try await drain(b)
        let received = try await b.state()
        let copy = try XCTUnwrap(received.videos.values.first)
        XCTAssertEqual(copy.quality, .hd30)
        XCTAssertEqual(copy.durationMS, 90_000)
        XCTAssertEqual(copy.key, clip.key)
        // Routing data never names the format or its length.
        let reservation = await mail.reservation
        let body = try XCTUnwrap(reservation)
        for secret in ["hd30", "90000", "needs", "quality"] { XCTAssertNil(body.range(of: Data(secret.utf8)), secret) }
    }

    func testTextArrivesAndStaysOutOfRequestsAndHistory() async throws {
        let (a, b, c) = try await setup()
        let group = try await a.service.create(title: "Group", peers: [b.id, c.id])
        try await b.service.refresh()
        try await c.service.refresh()
        let roster = try await a.state().audience(for: group)
        let caption = try XCTUnwrap(SnapCaption(text: "Marmalade sunset", y: 0.75))
        let captioned = VideoMetadata(quality: .uhd30, durationMS: 2_345, hasAudio: true, caption: caption)
        for (thread, audience) in [(ConversationID.direct(b.id), nil), (.group(group), roster)] {
            let clip = try seal(a)
            _ = try await a.exchange.sendVideo(clip, draft: captioned, to: thread, playback: .loop, retention: .saved,
                                               expectedPolicy: .initial, audience: audience)
            try await drain(a)
            let sent = try await a.state()
            XCTAssertEqual(sent.videos[clip.assetID]?.caption, caption, "The sender sees it too")
            for phone in audience == nil ? [b] : [b, c] {
                try await drain(phone)
                let received = try await phone.state()
                let copy = try XCTUnwrap(received.videos.values.first { $0.key == clip.key })
                XCTAssertEqual(copy.caption, caption)
                for state in [sent, received] {
                    for item in state.history.values {
                        XCTAssertFalse(String(describing: item).contains("Marmalade"))
                        XCTAssertNil(try JSONEncoder().encode(item).range(of: Data("Marmalade".utf8)))
                    }
                    let label = ChatActivity(Array(state.history.values))?.label
                    XCTAssertEqual(label?.contains("Marmalade"), false)
                }
            }
        }
        let requests = await mail.requests
        XCTAssertFalse(requests.isEmpty)
        for request in requests {
            for secret in ["Marmalade", "caption", Data("Marmalade".utf8).base64EncodedString()] {
                XCTAssertNil(request.range(of: Data(secret.utf8)), secret)
            }
        }
    }

    func testADrawingArrivesAndStaysOutOfRequests() async throws {
        let (a, b, _) = try await setup()
        let lines = [SnapDrawing.Stroke(color: [255, 59, 48], width: 0.01, points: [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.4, y: 0.8)])]
        let drawing = try XCTUnwrap(SnapDrawing(lines))
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(
            clip, draft: VideoMetadata(quality: .uhd30, durationMS: 2_345, hasAudio: true, drawing: drawing), to: .direct(b.id),
            playback: .loop, retention: .saved, expectedPolicy: .initial, audience: nil)
        try await drain(a)
        try await drain(b)
        let sent = try await a.state().videos[clip.assetID]
        let received = try await b.state().videos.values.first { $0.key == clip.key }
        XCTAssertEqual(sent?.drawing, drawing, "The sender sees it too")
        XCTAssertEqual(received?.drawing, drawing)
        let secret = try XCTUnwrap(String(data: JSONEncoder().encode(drawing), encoding: .utf8)).filter { $0 != "\"" }
        let requests = await mail.requests
        XCTAssertFalse(requests.isEmpty)
        for request in requests {
            for word in [secret, "drawing"] { XCTAssertNil(request.range(of: Data(word.utf8)), word) }
        }
    }

    func testTheLongestVideoWithTheMostTextAndLinesFitsOneMessage() async throws {
        let (a, b, _) = try await setup()
        let line = SnapDrawing.Stroke(color: [255, 59, 48], width: 0.01, points: [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.4, y: 0.8)])
        let drawing = try XCTUnwrap(SnapDrawing(Array(repeating: line, count: (SnapDrawing.maximumBytes - 1) / 15)))
        XCTAssertGreaterThan(try JSONEncoder().encode(drawing).count, SnapDrawing.maximumBytes * 4 / 3 - 40, "Nearly full")
        let caption = try XCTUnwrap(SnapCaption(text: String(repeating: "👩‍👩‍👧‍👦", count: 200), y: 0.5))
        let parts = (0..<VideoManifest.maximumParts).map {
            VideoManifest.Part(index: $0, size: VideoManifest.partSize, digest: Data(SHA256.hash(data: Data([UInt8($0)]))))
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let descriptor = VideoDescriptor(
            manifest: VideoManifest(parts: parts), key: Data(repeating: 3, count: 32), sender: a.card, recipient: b.card, context: nil,
            messageID: UUID(), deliveryID: UUID(), issuedAt: now, expiresAt: now + Snap.lifetimeMilliseconds, quality: .hd30,
            hasAudio: true, durationMS: 480_000, retention: .saved, playback: .loop, policy: .initial, openToken: UUID(),
            caption: caption, drawing: drawing)
        let engine = SignalEngine(id: a.id, records: try await a.state().records, pins: [b.id: b.card.identityKey])
        // A group adds less than 1 KB.
        XCTAssertLessThan(try descriptor.sealed(by: engine, now: descriptor.issuedAt).packet.count, 65_536 - 2_048)
    }

    func testInvalidTextRejectsTheVideo() async throws {
        let (b, a, _) = try await setup()
        _ = try await b.exchange.sendText("hello", to: a.id, expectedPolicy: .initial)
        try await drain(b)
        try await drain(a)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await drain(a)
        let forged = try await a.vault.transaction { state in
            let descriptor = try XCTUnwrap(state.videos[clip.assetID])
            var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(descriptor)) as? [String: Any])
            payload["caption"] = ["text": String(repeating: "a", count: 8_193), "y": 0.5] as [String: Any]
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            let packet = try engine.seal(JSONSerialization.data(withJSONObject: payload), to: b.id)
            state.records = try engine.records()
            return Envelope(deliveryID: descriptor.deliveryID.relayID, recipient: b.id.relayID,
                            expiresAt: descriptor.expiresAt, kind: packet.kind, packet: packet.bytes,
                            attachmentID: clip.manifest.attachmentID.relayID, ciphertext: nil,
                            sender: a.id.relayID, videoManifest: clip.manifest)
        }
        try await mail.redeliver(forged)
        try await b.sync()
        let rejected = try await b.state()
        XCTAssertTrue(rejected.videos.isEmpty && rejected.videoInbox.isEmpty && rejected.videoAssets.isEmpty)
        XCTAssertFalse(rejected.history.values.contains { !$0.outgoing })
    }

    /// Store a queued upload as Build 6 did, with its packets already sealed. Return them.
    private func useBuild6Format(_ clip: SealedVideo, on a: GroupPhone) async throws -> [Data] {
        try await a.vault.transaction { state in
            let send = try XCTUnwrap(state.videoOutbox[clip.assetID])
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(send)) as? [String: Any])
            XCTAssertNotNil(fields.removeValue(forKey: "needs"))
            var copies = try XCTUnwrap(fields["copies"] as? [[String: Any]])
            var batch = fields["batch"] as? [String: Any]
            var entries = batch?["entries"] as? [[String: Any]]
            let pins = Dictionary(uniqueKeysWithValues: send.copies.map { ($0.peer.id, $0.peer.identityKey) })
            let engine = SignalEngine(id: a.id, records: state.records, pins: pins)
            for (index, copy) in send.copies.enumerated() {
                guard let json = copies[index].removeValue(forKey: "descriptor") else { continue }
                let bytes = try JSONSerialization.data(withJSONObject: json)
                let descriptor = try JSONDecoder().decode(Build6.VideoDescriptor.self, from: bytes)
                let packet = try ControlPacket(engine.seal(JSONEncoder().encode(descriptor), to: copy.peer.id))
                copies[index]["packet"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(packet))
                var envelope = packet.delivery(to: copy.peer.id, id: copy.deliveryID, expiresAt: send.expiresAt,
                                               attachment: clip.manifest.attachmentID)
                envelope.videoManifest = clip.manifest
                entries?[index]["digest"] = try envelope.digest(sender: a.id).base64EncodedString()
            }
            state.records = try engine.records()
            batch?["entries"] = entries
            fields["batch"] = batch
            fields["copies"] = copies
            state.videoOutbox[clip.assetID] = try JSONDecoder().decode(
                VideoSend.self, from: JSONSerialization.data(withJSONObject: fields))
            return try copies.map {
                try XCTUnwrap(Data(base64Encoded: XCTUnwrap(($0["packet"] as? [String: Any])?["packet"] as? String)))
            }
        }
    }

    func testUploadQueuedByBuild6Resumes() async throws {
        for inGroup in [false, true] {
            for reserved in [false, true] {
                let name = (inGroup ? "group" : "direct") + (reserved ? " reserved" : " queued")
                let relay = VideoMailbox()
                let (a, b, c) = try await setup(relay)
                var roster: GroupAudience?
                if inGroup {
                    let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
                    roster = try await a.state().audience(for: id)
                }
                let clip = try seal(a, twoParts: true)
                _ = try await a.exchange.sendVideo(clip, draft: draft, to: roster.map { .group($0.id) } ?? .direct(b.id),
                                                   playback: .once, retention: .replay, expectedPolicy: nil, audience: roster)
                let packets = try await useBuild6Format(clip, on: a)
                try await assertNoKey(clip, on: a, name)
                await relay.downgrade(b.id)
                if reserved { try await a.syncPart() }
                try await drain(try relaunched(a))
                let sent = try await a.state()
                XCTAssertEqual(sent.history[clip.assetID]?.status, .sent, name)
                let reserves = await relay.reserves, commits = await relay.commits
                XCTAssertEqual(reserves.count, 1, name)
                XCTAssertEqual(commits.count, 1, name)
                func object(_ data: Data?) throws -> [String: Any] {
                    try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
                }
                let body = try object(commits.first)
                let sealed = try XCTUnwrap(body["deliveries"] as? [[String: Any]]).compactMap { $0["packet"] as? String }
                XCTAssertEqual(sealed, packets.map { $0.base64EncodedString() }, name)
                if inGroup {
                    let batch = try XCTUnwrap(object(reserves.first)["batch"] as? NSDictionary)
                    XCTAssertEqual(batch, body["batch"] as? NSDictionary, name)
                }
                for phone in inGroup ? [b, c] : [b] {
                    try await drain(phone)
                    try await assertPlayable(clip, on: phone, name)
                }
                try await tearDown()
            }
        }
    }

    func testUploadSubmittedByBuild6IsResentUnchanged() async throws {
        for inGroup in [false, true] {
            for fault in ["commit", "lostCommit"] {
                let name = fault + (inGroup ? " group" : " direct"), relay = VideoMailbox(), start = Date()
                let (a, b, c) = try await setup(relay)
                var roster: GroupAudience?
                if inGroup {
                    let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
                    roster = try await a.state().audience(for: id)
                }
                let clip = try seal(a, twoParts: true)
                _ = try await a.exchange.sendVideo(clip, draft: draft, to: roster.map { .group($0.id) } ?? .direct(b.id),
                                                   playback: .once, retention: .replay, expectedPolicy: nil, audience: roster)
                _ = try await useBuild6Format(clip, on: a)
                await relay.fail(fault)
                do { try await drain(a, now: start); XCTFail(name) } catch URLError.timedOut {}
                let submitted = try await a.state().videoOutbox[clip.assetID]
                XCTAssertEqual(submitted?.submitted, true, name)
                try await drain(try relaunched(a), now: start + 5)
                let sent = try await a.state()
                XCTAssertEqual(sent.history[clip.assetID]?.status, .sent, name)
                let commits = await relay.commits
                XCTAssertEqual(commits.count, 2, name)
                XCTAssertEqual(commits.first, commits.last, name)
                for phone in inGroup ? [b, c] : [b] {
                    try await drain(phone)
                    try await assertPlayable(clip, on: phone, name)
                }
                try await tearDown()
            }
        }
    }

    func testChangedRosterStopsUncommittedTransfer() async throws {
        let (a, b, c) = try await setup()
        let id = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: id)
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(id), playback: .once,
                                           retention: .replay, expectedPolicy: nil, audience: roster)
        try await a.syncPart()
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
                                               retention: .replay, expectedPolicy: nil, audience: roster)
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
        XCTAssertEqual(received.friendWaits?.count, 1, "They never confirmed")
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
            _ = try state.consumeVideo(id, in: .direct(a.id), now: Date())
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
        try await a.syncPart()
        let started = try await a.state()
        let upload = try XCTUnwrap(started.videoOutbox[clip.assetID]?.uploadID)
        await mail.interceptStatus {
            try await a.vault.transaction { $0.account = Account(card: a.card, credential: Data([2]), pending: []) }
        }
        do { try await a.sync(); XCTFail("The previous account cannot continue the upload") }
        catch Pairing.Failure.identityChanged {}
        let commits = await mail.commits
        XCTAssertTrue(commits.isEmpty)
        // Its key belonged to the previous account, so the video has to be sent again.
        let state = try await a.state()
        XCTAssertTrue(state.videoOutbox.isEmpty)
        XCTAssertEqual(state.history[clip.assetID]?.status, .failed)
        XCTAssertEqual(state.videoCancellations.keys.first, upload)
        try await assertNoKey(clip, on: a)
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
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
        let acks = await mail.acks
        XCTAssertTrue(acks.isEmpty)
    }

    func testDirectTrustRecheckedAfterStatus() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await a.syncPart()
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
        try await a.syncPart()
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
        try await a.syncPart()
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
                                           retention: .replay, expectedPolicy: nil, audience: roster)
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
        try await b.sync()
        let rejected = try await b.state()
        XCTAssertFalse(rejected.records.hasSession(with: a.id), "Signal opens a packet once")
        XCTAssertEqual(rejected.videoRejections.values.map(\.isSettled), [false])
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
        try await b.syncPart()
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

    /// What A's phone would send if it described its saved clip in another way.
    private func resealed(_ clip: SealedVideo, by a: GroupPhone, for b: GroupPhone, delivery: UUID? = nil, early: Int64 = 0,
                          change: @Sendable (inout [String: Any]) -> Void) async throws -> Envelope {
        try await a.vault.transaction { state in
            let descriptor = try XCTUnwrap(state.videos[clip.assetID])
            var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(descriptor)) as? [String: Any])
            let delivery = delivery ?? descriptor.deliveryID
            payload["deliveryID"] = delivery.relayID
            change(&payload)
            let engine = SignalEngine(id: a.id, records: state.records, pins: [b.id: b.card.identityKey])
            let packet = try engine.seal(JSONSerialization.data(withJSONObject: payload), to: b.id)
            state.records = try engine.records()
            return Envelope(deliveryID: delivery.relayID, recipient: b.id.relayID,
                            expiresAt: descriptor.expiresAt - early, kind: packet.kind, packet: packet.bytes,
                            attachmentID: clip.manifest.attachmentID.relayID, ciphertext: nil,
                            sender: a.id.relayID, videoManifest: clip.manifest)
        }
    }

    // MARK: A clock that is wrong

    func testAVideoIsAcceptedOnceTheClockIsRight() async throws {
        let (a, b, _) = try await setup()
        let clip = try await send(a, to: b)
        try await drain(a)
        for attempt in 1...2 {
            do {
                try await b.sync(now: Date() - 360)
                XCTFail("Expected another try later")
            } catch ChatPacket.Failure.wrongClock {}
            let state = try await b.state(), fetches = await mail.fetches
            XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty && state.videoRejections.isEmpty)
            XCTAssertEqual(fetches, attempt)
        }
        try await drain(b)
        let state = try await b.state()
        XCTAssertEqual(state.videos.values.map(\.key), [clip.key])
    }

    func testAClockThatGoesWrongDuringADownloadLosesNothing() async throws {
        let download = try await downloading(), b = download.b
        do {
            try await b.sync(now: Date() - 360)
            XCTFail("Expected another try later")
        } catch ChatPacket.Failure.wrongClock {}
        try await drain(b, now: Date() + 3)
        try await assertPlayable(download.clip, on: b)
        let reads = await download.relay.clips.reads
        XCTAssertEqual(reads, [0, 1], "The parts were good")
    }

    // The clock was ten hours ahead when something failed, and each wait ends by that clock.
    func testAPartIsTriedAgainOnceTheClockIsRight() async throws {
        let download = try await downloading(), b = download.b
        await download.relay.clips.fail("delay")
        do { try await b.sync(now: Date() + 36_000); XCTFail("No answer") } catch URLError.timedOut {}
        try await drain(b)
        try await assertPlayable(download.clip, on: b)
    }

    func testAnUploadIsTriedAgainOnceTheClockIsRight() async throws {
        for fault in ["part", "lostCommit"] {
            let (a, b, _) = try await setup()
            _ = try await send(a, to: b)
            await mail.fail(fault)
            do { try await drain(a, now: Date() + 36_000); XCTFail("No answer") } catch URLError.timedOut {}
            var state = try await a.state()
            XCTAssertEqual(state.videoOutbox.values.map(\.submitted), [fault == "lostCommit"], fault)
            try await drain(a)
            state = try await a.state()
            XCTAssertTrue(state.videoOutbox.isEmpty, fault)
            XCTAssertEqual(state.history.values.map(\.status), [.sent], fault)
            try await tearDown()
        }
    }

    func testACancellationIsTriedAgainOnceTheClockIsRight() async throws {
        let (a, b, _) = try await setup()
        _ = try await send(a, to: b)
        await mail.fail("rejectPart")
        await mail.fail("cancelReply")
        try await drain(a, now: Date() + 36_000)
        var cancelled = await mail.cancellations
        XCTAssertEqual(cancelled.count, 1)
        try await drain(a)
        cancelled = await mail.cancellations
        XCTAssertEqual(cancelled.count, 2)
        let state = try await a.state()
        XCTAssertTrue(state.videoCancellations.isEmpty)
    }

    /// Only what is settled may last until the end, as that is what a corrected clock leaves alone.
    func testAWaitNeverPassesForTheEnd() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a)
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await drain(a)
        // Nobody can open this one.
        let sent = try await resealed(clip, by: a, for: b) { _ in }
        let broken = Envelope(deliveryID: sent.deliveryID, recipient: sent.recipient, expiresAt: sent.expiresAt, kind: 2,
                              packet: Data(repeating: 1, count: 64), attachmentID: sent.attachmentID, ciphertext: nil,
                              sender: sent.sender, videoManifest: sent.videoManifest)
        try await mail.redeliver(broken)
        let end = Date(timeIntervalSince1970: Double(sent.expiresAt) / 1000)
        // The second time it is known by its digest.
        for left in [100.0, 30] {
            do { try await b.sync(now: end - left) } catch is UnreadablePacket {}
            let rejection = try await b.state().videoRejections.values.first
            XCTAssertEqual(rejection?.isSettled, false, "\(left)")
            XCTAssertEqual(rejection?.holds(at: Int64(end.timeIntervalSince1970 * 1000) - 36_000_000), false, "\(left)")
        }
        let fetches = await mail.fetches
        XCTAssertEqual(fetches, 2)
    }

    // MARK: What can't be read

    func testAVideoThatCanNeverBeReadIsSettledOnce() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a), start = Date()
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await drain(a, now: start)
        try await mail.redeliver(resealed(clip, by: a, for: b) { $0["version"] = 2 })
        for wait in [0.0, 1, 90, 400, 4_000, 80_000] {
            let result = try await b.exchange.syncAll(now: start + wait)
            XCTAssertNil(result.failure, "Nothing is wrong with the connection")
        }
        let (reads, fetches, acks) = await (mail.reads, mail.fetches, mail.acks)
        XCTAssertEqual(reads, [])
        XCTAssertEqual(fetches, 1)
        XCTAssertTrue(acks.isEmpty)
        var state = try await b.state()
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty && state.history.isEmpty && state.receipts.isEmpty)
        // The same message in a new envelope, as this build knows it.
        try await mail.redeliver(resealed(clip, by: a, for: b, delivery: UUID()) { _ in })
        try await drain(b, now: start + 80_001)
        state = try await b.state()
        XCTAssertEqual(state.videos.values.map(\.key), [clip.key])
    }

    // Every part is what the sender's message lists, so the same parts would only come again.
    func testAVideoSealedWithAnotherKeyIsRejectedForGood() async throws {
        let (a, b, _) = try await setup()
        let clip = try seal(a, twoParts: true), start = Date()
        _ = try await a.exchange.sendVideo(clip, draft: draft, to: .direct(b.id), playback: .once,
                                           retention: .saved, expectedPolicy: .initial, audience: nil)
        try await drain(a, now: start)
        // It ends first, so its turn comes first.
        try await mail.redeliver(resealed(clip, by: a, for: b, early: 180_000) {
            $0["key"] = Data(repeating: 1, count: 32).base64EncodedString()
        })
        let good = try await send(a, to: b)
        try await drain(a)
        // Nobody can mend it, so the first pass says nothing and goes on with the next video.
        try await drain(b, now: start + 1)
        var state = try await b.state()
        XCTAssertEqual(state.videos.values.map(\.manifest), [good.manifest])
        for wait in [2.0, 3, 90, 400, 4_000] { try await drain(b, now: start + wait) }
        let (reads, fetches, acks) = await (mail.reads, mail.fetches, mail.acks)
        XCTAssertEqual(reads, [0, 1, 0], "Its parts were downloaded again")
        XCTAssertEqual(fetches, 2)
        XCTAssertEqual(acks.count, 1, "Only the good one")
        state = try await b.state()
        XCTAssertTrue(state.videoInbox.isEmpty && state.videoDownloads.isEmpty)
        XCTAssertEqual(state.videos.values.map(\.manifest), [good.manifest])
        XCTAssertEqual(state.history.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: b.vault.videoFiles.staging.path), [])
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
                                           retention: .replay, expectedPolicy: nil, audience: roster)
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
        try await b.syncPart(now: now)
        let restarted = GroupPhone(namespace: b.namespace, card: b.card, vault: try Vault(namespace: b.namespace), relay: b.relay)
        try await drain(restarted, now: now + 1)
        try await drain(restarted, now: now + 90)
        let state = try await restarted.state()
        XCTAssertEqual(state.videos.values.map(\.key), [healthy.key])
        XCTAssertTrue(state.videoDownloads.isEmpty)
        let acks = await mail.acks
        XCTAssertEqual(acks.count, 1)
        XCTAssertFalse(acks.contains(bad))
        // An invalid packet is refused before any of its parts are fetched.
        let reads = await mail.reads
        XCTAssertEqual(reads, missing ? [0, 0] : [0])
    }

    func testRejectedCommitsReleaseBothUnfinishedSlots() async throws {
        let (a, b, c) = try await setup()
        let group = try await a.service.create(title: "Group", peers: [b.id, c.id])
        let roster = try await a.state().audience(for: group)
        for _ in 0..<2 {
            let clip = try seal(a)
            _ = try await a.exchange.sendVideo(clip, draft: draft, to: .group(group), playback: .once,
                                               retention: .replay, expectedPolicy: nil, audience: roster)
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
                                           retention: .replay, expectedPolicy: nil, audience: roster)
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
        try await assertNoKey(clip, on: sender)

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
                copies: copies, generations: send.generations, policy: send.policy, needs: send.needs, deadline: send.deadline,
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
