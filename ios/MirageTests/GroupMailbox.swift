import Foundation
import SignalKit
import XCTest
@testable import Mirage

struct GroupPhone: Sendable {
    let namespace: UUID
    let card: Card
    let vault: Vault
    let relay: Relay

    var id: UUID { card.id }
    var service: GroupService { GroupService(vault: vault, relay: relay) }
    var exchange: Exchange { Exchange(vault: vault, relay: relay) }

    func state() async throws -> LocalState { try await vault.inspect { state, _ in state } }
    func sync(now: Date = Date()) async throws { try await exchange.sync(now: now) }

    /// One sync that has time for a single part, commit or cancellation. Returns whether more could go on.
    @discardableResult
    func syncPart(now: Date = Date()) async throws -> Bool {
        try await Exchange(vault: vault, relay: relay, videoTime: .zero).sync(now: now)
    }

    /// Fails if this looks like a lost connection. Returns the seconds until the next wait ends, to the nearest one.
    /// A sync counts in whole milliseconds, so a wait can end just before its last second is full.
    func resend(now: Date) async throws -> Int? {
        let result = try await exchange.syncAll(now: now)
        XCTAssertNil(result.failure)
        return result.resend.map { Int($0.timeIntervalSince(now).rounded()) }
    }

    func verify(_ peer: Self, in group: UUID) async throws {
        let pairing = Pairing(vault: vault, relay: relay)
        let number = try await pairing.fingerprint(for: peer.card).number
        try await pairing.verify(peer.card, proof: .number(number), in: group)
    }
}

extension Packet {
    /// The first message from a phone that has the sender's ID, but not the key this phone knows for them.
    static func underAnotherKey(from sender: UUID, to recipient: PublicBundle) throws -> Packet {
        let peer = try XCTUnwrap(UUID(uuidString: recipient.owner))
        let engine = SignalEngine(id: sender, records: .init(), pins: [peer: recipient.identityKey])
        _ = try engine.bootstrap()
        try engine.establish(recipient)
        return try engine.seal(Data([1]), to: peer)
    }
}

/// A busy Mac takes a while for a sync, and a wait begins when the relay refuses.
func assertClose(_ seconds: Int?, _ expected: Int?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    guard let seconds, let expected else { return XCTAssertEqual(seconds, expected, message, file: file, line: line) }
    XCTAssertTrue((expected...expected + 5).contains(seconds), "\(seconds), not \(expected). \(message)", file: file, line: line)
}

// Local transport only. Each vault has its own identity, prekeys and Signal sessions.
// Only the creator (first phone) starts with friends.
actor GroupMailbox {
    typealias Object = [String: Any]

    private(set) var bundles = RelayBundles()
    private var snapshots: [String: Object] = [:]
    private var staleRead: Object?
    private var changes: [String: Data] = [:]
    private var manifests: [String: Object] = [:]
    private var settings: [String: TimerChange] = [:]
    private var winners: [UUID: PolicyStamp] = [:]
    private(set) var admissions: [GroupBatch] = []
    private(set) var uploads: [GroupUpload] = []
    private(set) var fetched: [String] = []
    private(set) var acknowledged: [String] = []
    private(set) var muted: [String] = []
    /// An older relay leaves this out of the list.
    private var listsAttachments = false
    private var deliveries: [String: Object] = [:]
    private(set) var requests: [Data] = []
    private var faults: Set<String> = []
    private var capacity = 16
    private var singleSlot: String?

    func limitInbox(of peer: UUID) { singleSlot = peer.relayID }

    func fail(_ fault: String) { faults.insert(fault) }
    func listAttachments() { listsAttachments = true }
    func evictChangeReceipts() { changes.removeAll() }
    func limit(_ maximum: Int) { capacity = maximum }
    func replaceKeys(of peer: UUID, with bundles: [PublicBundle]) { self.bundles.stock(bundles, for: peer.relayID) }
    func useUpKeys(of peer: UUID) { bundles.empty(peer) }
    func setOlder(_ value: Bool) { bundles.isOlder = value }
    func answerLastResort(with status: Int?) { bundles.lastResortAnswer = status }
    /// How many deliveries wait for them.
    func waiting(for peer: UUID) -> Int { deliveries.values.count { $0["recipient"] as? String == peer.relayID } }

    func phones(_ namespaces: [UUID]) async throws -> (GroupPhone, GroupPhone, GroupPhone, GroupPhone) {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { try await self.respond($0) }
        let ids = namespaces.map { _ in UUID() }
        let engines = ids.map { SignalEngine(id: $0, records: .init(), pins: [:]) }
        let bundles = try engines.map { try $0.bootstrap() }
        let cards = zip(ids, bundles).map { Card(id: $0, identityKey: $1.identityKey) }
        let pins = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.identityKey) })
        let owner = SignalEngine(id: ids[0], records: try engines[0].records(), pins: pins)
        for bundle in bundles.dropFirst() { try owner.establish(bundle) }
        var phones: [GroupPhone] = []
        for index in namespaces.indices {
            let engine = index == 0 ? owner : engines[index]
            // Each one-time key opens one session, as with a real relay.
            self.bundles.stock(try (0..<6).map { _ in try engine.bootstrap() }, for: ids[index].relayID)
            let records = try engine.records()
            let vault = try Vault(namespace: namespaces[index])
            try await vault.transaction { state in
                state.account = Account(card: cards[index], credential: Data([1]), pending: [])
                state.records = records
                for card in cards where index == 0 ? card != cards[0] : card == cards[0] {
                    state.contacts[card.id] = Contact(card: card, isFriend: true, localVerified: true, remoteVerified: true)
                }
            }
            phones.append(GroupPhone(namespace: namespaces[index], card: cards[index], vault: vault, relay: relay))
        }
        return (phones[0], phones[1], phones[2], phones[3])
    }

    func timer(_ setting: TimerSetting, policy: PolicyStamp) throws {
        let groupID = setting.group.groupID.uuidString.lowercased()
        var snapshot = try XCTUnwrap(snapshots[groupID])
        var head = try XCTUnwrap(snapshot["head"] as? Object)
        head["policy"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(policy))
        snapshot["head"] = head
        snapshot["timer"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(setting))
        snapshots[groupID] = snapshot
    }

    func save(_ group: UUID) throws -> Data {
        try JSONSerialization.data(withJSONObject: XCTUnwrap(snapshots[group.uuidString.lowercased()]))
    }

    func restore(_ data: Data) throws {
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        let head = try XCTUnwrap(snapshot["head"] as? Object)
        snapshots[try XCTUnwrap(head["groupID"] as? String)] = snapshot
    }

    func respond(_ request: URLRequest) throws -> (Int, Data) {
        let bytes = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
        let actor = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mirage-Device"))
        let path = try XCTUnwrap(request.url?.path)
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.httpMethod, "POST")
        let deliveryID = body["deliveryID"] as? String
        let groupID = body["groupID"] as? String
        func json(_ value: Any) throws -> (Int, Data) { (200, try JSONSerialization.data(withJSONObject: value)) }
        func includes(_ head: Object) -> Bool {
            (head["members"] as? [Object])?.contains { $0["id"] as? String == actor } == true
        }
        switch path {
        case "/v1/count": return try json(["count": 16])
        case "/v1/claim":
            // Neither an ordinary bundle nor, when asked for it next, a last-resort one.
            if faults.contains("noKeys") {
                if body["lastResort"] != nil { faults.remove("noKeys") }
                return (409, Data())
            }
            return try bundles.claim(bytes)
        case "/v1/group-list":
            if faults.remove("list") != nil { throw URLError(.timedOut) }
            if faults.remove("omit") != nil { return try json(["capacity": capacity, "entries": []]) }
            let cursor = body["cursor"] as? String ?? ""
            let entries = snapshots.keys.sorted().filter { $0 > cursor }.compactMap { group -> Object? in
                guard let head = snapshots[group]?["head"] as? Object, includes(head) else { return nil }
                return head.filter { ["groupID", "revision", "policy"].contains($0.key) }
            }
            var page: Object = ["capacity": capacity, "entries": Array(entries.prefix(1))]
            if entries.count > 1 { page["cursor"] = entries[0]["groupID"] }
            return try json(page)
        case "/v1/group-change":
            requests.append(bytes)
            let group = try XCTUnwrap(groupID)
            let change = try XCTUnwrap(body["changeID"] as? String)
            if let prior = changes[change] { return (200, prior) }
            let operation = try XCTUnwrap(body["operation"] as? String)
            let revision = try XCTUnwrap(body["expectedRevision"] as? Int) + 1
            let old = snapshots[group]?["head"] as? Object
            guard (old?["revision"] as? Int ?? 0) == revision - 1 else { return (409, Data()) }
            if let old {
                let head = try JSONDecoder().decode(GroupHead.self, from: JSONSerialization.data(withJSONObject: old))
                let change = try JSONDecoder().decode(GroupChange.self, from: bytes)
                guard head.policy == change.expectedPolicy else { return (409, Data()) }
            }
            if faults.remove("staleRead") != nil { staleRead = snapshots[group] }
            var head: Object = ["groupID": group, "creator": old?["creator"] as? String ?? actor,
                                "revision": revision, "policy": try XCTUnwrap(body["expectedPolicy"]),
                                "closed": operation == "close", "members": body["members"] ?? []]
            let response = try json(head)
            changes[change] = response.1
            if operation == "leave" || operation == "remove" {
                let target = (body["target"] as? Object)?["id"] as? String ?? actor
                head["members"] = (old?["members"] as? [Object])?.filter { $0["id"] as? String != target }
                snapshots[group]?["head"] = head
            } else {
                snapshots[group] = ["head": head, "introductionRevision": revision, "copies": body["copies"] ?? [:]]
                settings[group] = nil
            }
            if faults.remove("change") != nil { throw URLError(.timedOut) }
            return response
        case "/v1/group-read":
            defer { staleRead = nil }
            guard let groupID, var snapshot = staleRead ?? snapshots[groupID], let head = snapshot["head"] as? Object,
                  includes(head) else { return (403, Data()) }
            snapshot["copies"] = (snapshot["copies"] as? Object)?.filter { $0.key == actor }
            if let setting = settings[groupID], let copy = setting.copies[actor] {
                let batch = setting.batch
                let entry = try XCTUnwrap(batch.entries.first { $0.recipient.id.relayID == actor })
                let receipt = GroupReceipt(groupID: batch.groupID, revision: batch.revision, sender: batch.sender,
                                           messageID: batch.messageID, expiresAt: batch.expiresAt,
                                           expectedPolicy: batch.expectedPolicy, verificationPeer: nil,
                                           recipient: entry.recipient, deliveryID: entry.deliveryID,
                                           digest: try XCTUnwrap(entry.digest))
                let timer = TimerSetting(group: receipt, copy: copy)
                snapshot["timer"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(timer))
            }
            return try json(snapshot)
        case "/v1/group-timer":
            let change = try JSONDecoder().decode(TimerChange.self, from: bytes)
            if let old = winners[change.batch.messageID] { return (200, try JSONEncoder().encode(old)) }
            let id = change.batch.groupID.relayID
            var snapshot = try XCTUnwrap(snapshots[id])
            var head = try XCTUnwrap(snapshot["head"] as? Object)
            let current = try JSONDecoder().decode(GroupHead.self, from: JSONSerialization.data(withJSONObject: head))
            let batch = change.batch
            let peers = current.members.filter { $0.id.relayID != actor }
            guard current.members.contains(batch.sender), batch.sender.id.relayID == actor,
                  current.revision == batch.revision, let base = batch.expectedPolicy,
                  current.policy == base || settings[id]?.batch.expectedPolicy == base,
                  change.policy.author == actor, change.policy.revision == base.revision + 1,
                  Set(peers) == Set(batch.entries.map(\.recipient)),
                  Set(peers.map { $0.id.relayID }) == Set(change.copies.keys) else { return (409, Data()) }
            let winner = max(current.policy, change.policy)
            if winner == change.policy {
                head["policy"] = body["policy"]
                snapshot["head"] = head
                snapshot["timer"] = nil
                settings[id] = change
                snapshots[id] = snapshot
            }
            winners[batch.messageID] = winner
            if faults.remove("timer") != nil { throw URLError(.timedOut) }
            return (200, try JSONEncoder().encode(winner))
        case "/v1/group-admit":
            let id = try XCTUnwrap(body["messageID"] as? String)
            let batch = try JSONDecoder().decode(GroupBatch.self, from: bytes)
            admissions.append(batch)
            if let old = manifests[id] {
                guard try JSONDecoder().decode(GroupBatch.self, from: JSONSerialization.data(withJSONObject: old)) == batch
                else { return (409, Data()) }
            } else {
                let head = try XCTUnwrap(snapshots[batch.groupID.relayID]?["head"] as? Object)
                let current = try JSONDecoder().decode(GroupHead.self, from: JSONSerialization.data(withJSONObject: head))
                guard batch.sender.id.relayID == actor, current.members.contains(batch.sender),
                      current.revision == batch.revision,
                      batch.expectedPolicy == nil || batch.expectedPolicy == current.policy else { return (409, Data()) }
            }
            manifests[id] = body
            if faults.remove("admitted") != nil { throw URLError(.timedOut) }
            return try json(["messageID": id, "deadline": try XCTUnwrap(body["expiresAt"])])
        case "/v1/group-send", "/v1/send":
            if path == "/v1/send", faults.remove("beforeDirectStore") != nil { throw URLError(.timedOut) }
            if path == "/v1/send", faults.remove("rejectDirect") != nil { return (409, Data()) }
            var message = body
            if let messageID = body["messageID"] as? String {
                let upload = try JSONDecoder().decode(GroupUpload.self, from: bytes)
                uploads.append(upload)
                if faults.remove("quota-" + upload.delivery.recipient) != nil { return (429, Data()) }
                if faults.remove("revoked-" + upload.delivery.recipient) != nil { return (409, Data()) }
                message = try XCTUnwrap(body["delivery"] as? Object)
                var manifest = try XCTUnwrap(manifests[messageID])
                let entries = try XCTUnwrap(manifest.removeValue(forKey: "entries") as? [Object])
                let entry = try XCTUnwrap(entries.first { $0["deliveryID"] as? String == message["deliveryID"] as? String })
                manifest.merge(entry) { _, new in new }
                message["group"] = manifest
            }
            if let singleSlot, message["recipient"] as? String == singleSlot,
               deliveries.values.contains(where: { $0["recipient"] as? String == singleSlot }) {
                return (429, Data())
            }
            message["sender"] = actor
            deliveries[try XCTUnwrap(message["deliveryID"] as? String)] = message
        case "/v1/list":
            var rows = deliveries.values.filter { $0["recipient"] as? String == actor }
            if faults.remove("contentFirst") != nil {
                rows.sort { ($0["group"] as? Object)?["verificationPeer"] == nil &&
                    ($1["group"] as? Object)?["verificationPeer"] != nil }
            }
            return try json(["entries": rows.map { row in
                var entry = row.filter { ["sender", "deliveryID", "expiresAt"].contains($0.key) }
                if listsAttachments { entry["hasAttachment"] = row["attachmentID"] is String }
                return entry
            }])
        case "/v1/fetch":
            fetched.append(try XCTUnwrap(deliveryID))
            var message = try XCTUnwrap(deliveries[try XCTUnwrap(deliveryID)])
            if faults.remove("stripReceipt") != nil { message["group"] = nil }
            if faults.remove("logical") != nil {
                var receipt = try XCTUnwrap(message["group"] as? Object)
                receipt["messageID"] = UUID().relayID
                message["group"] = receipt
            }
            if faults.remove("proof") != nil {
                var receipt = try XCTUnwrap(message["group"] as? Object)
                receipt["verificationPeer"] = actor == receipt["verificationPeer"] as? String ? UUID().uuidString.lowercased() : actor
                message["group"] = receipt
            }
            // For a phone that fetches the picture on its own.
            if body["content"] as? Bool == false { message["ciphertext"] = nil }
            return try json(message)
        case "/v1/fetch-content":
            guard let picture = deliveries[try XCTUnwrap(deliveryID)]?["ciphertext"] as? String else { return (404, Data()) }
            return (200, try XCTUnwrap(Data(base64Encoded: picture)))
        case "/v1/ack":
            if faults.remove("ack") != nil { throw URLError(.timedOut) }
            acknowledged.append(try XCTUnwrap(deliveryID))
            deliveries[try XCTUnwrap(deliveryID)] = nil
        case "/v1/publish": return (try bundles.publish(bytes, by: actor), Data())
        case "/v1/mute": muted.append(try XCTUnwrap(body["id"] as? String))
        default: throw URLError(.badURL)
        }
        return (204, Data())
    }
}

extension Pairing {
    /// Someone who has just chosen a username asks to connect.
    func request(_ link: FriendLink, name: String) async throws {
        try await setUsername(name)
        try await request(link)
    }
}
