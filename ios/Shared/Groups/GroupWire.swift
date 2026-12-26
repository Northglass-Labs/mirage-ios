import CryptoKit
import Foundation
import SignalKit

extension UUID {
    var relayID: String { uuidString.lowercased() }
}

// Foundation's UUID encoder uses uppercase. The relay requires canonical lowercase
// identifiers, including nested participants in manifests.
@propertyWrapper
struct RelayID: Codable, Hashable, Sendable {
    var wrappedValue: UUID

    init(wrappedValue: UUID) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard let id = UUID(uuidString: value), value == id.relayID else { throw Relay.Failure.invalidResponse }
        wrappedValue = id
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(wrappedValue.relayID)
    }
}

struct PolicyStamp: Codable, Comparable, Sendable {
    static let maximumRevision: UInt64 = 9_007_199_254_740_991

    let revision: UInt64
    let author: String?

    init(_ policy: ChatPolicy) {
        revision = policy.revision
        author = policy.author?.relayID
    }

    var valid: Bool {
        if revision == 0 { return author == nil }
        guard let author else { return false }
        return revision <= Self.maximumRevision && UUID(uuidString: author)?.relayID == author
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.revision, lhs.author ?? "") < (rhs.revision, rhs.author ?? "")
    }

    func canFollow(_ known: Self) -> Bool {
        self >= known && revision - known.revision <= ChatPolicy.furthestStep
    }
}

struct GroupParticipant: Codable, Hashable, Sendable {
    @RelayID var id: UUID
    @RelayID var period: UUID
    let startRevision: UInt64

    init(_ member: GroupMember) {
        id = member.id
        period = member.period
        startRevision = member.startRevision
    }
}

struct ControlPacket: Codable, Equatable, Sendable {
    let kind: UInt8
    let packet: Data

    init(_ sealed: Packet) {
        kind = sealed.kind
        packet = sealed.bytes
    }

    func validated() throws -> Packet {
        guard (2...3).contains(kind), (1...16_384).contains(packet.count) else { throw Relay.Failure.invalidResponse }
        return Packet(kind: kind, bytes: packet)
    }

    var identifier: Data { Data(SHA256.hash(data: Data([kind]) + packet)) }

    func delivery(to peer: UUID, id: UUID, expiresAt: Int64, attachment: UUID? = nil, bytes: Data? = nil) -> Envelope {
        Envelope(deliveryID: id.relayID, recipient: peer.relayID, expiresAt: expiresAt, kind: kind, packet: packet,
                 attachmentID: attachment?.relayID, ciphertext: bytes, sender: nil)
    }
}

struct GroupChange: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable { case create, replace, remove, leave, close }

    @RelayID var groupID: UUID
    @RelayID var changeID: UUID
    let operation: Operation
    let expectedRevision: UInt64
    let expectedPolicy: PolicyStamp
    let members: [GroupParticipant]?
    let copies: [String: ControlPacket]?
    var target: GroupParticipant?
}

struct GroupHead: Codable, Sendable {
    @RelayID var groupID: UUID
    @RelayID var creator: UUID
    let revision: UInt64
    let members: [GroupParticipant]
    let policy: PolicyStamp
    let closed: Bool
}

struct GroupPage: Codable, Sendable {
    struct Summary: Codable, Sendable {
        @RelayID var groupID: UUID
        let revision: UInt64
        let policy: PolicyStamp
    }
    let capacity: Int
    let entries: [Summary]
    let cursor: String?
}

struct GroupSnapshot: Codable, Sendable {
    let head: GroupHead
    let introductionRevision: UInt64
    let copies: [String: ControlPacket]
    let timer: TimerSetting?
}

struct GroupEntry: Codable, Equatable, Sendable {
    let recipient: GroupParticipant
    @RelayID var deliveryID: UUID
    // A video's reservation leaves this out, because its packets are sealed after the upload.
    var digest: Data?
}

struct GroupBatch: Codable, Equatable, Sendable {
    @RelayID var groupID: UUID
    let revision: UInt64
    let sender: GroupParticipant
    @RelayID var messageID: UUID
    let expiresAt: Int64
    let expectedPolicy: PolicyStamp?
    let verificationPeer: String?
    var entries: [GroupEntry]
}

struct GroupAdmission: Codable, Sendable {
    @RelayID var messageID: UUID
    let deadline: Int64
}

struct GroupUpload: Codable, Sendable {
    @RelayID var groupID: UUID
    @RelayID var messageID: UUID
    let delivery: Envelope
}

struct GroupReceipt: Codable, Equatable, Sendable {
    @RelayID var groupID: UUID
    let revision: UInt64
    let sender: GroupParticipant
    @RelayID var messageID: UUID
    let expiresAt: Int64
    let expectedPolicy: PolicyStamp?
    let verificationPeer: String?
    let recipient: GroupParticipant
    @RelayID var deliveryID: UUID
    let digest: Data
}

struct TimerChange: Codable, Sendable {
    let batch: GroupBatch
    let policy: PolicyStamp
    let copies: [String: ControlPacket]
}

struct TimerSetting: Codable, Sendable {
    let group: GroupReceipt
    let copy: ControlPacket
}

// Only ever encoded inside the Signal packet.
struct GroupTimerPacket: Codable, Sendable {
    let proof: GroupProof
    let revision: UInt64
    let messageID: UUID
    let deliveryID: UUID
    let expiresAt: Int64
    let expectedPolicy: PolicyStamp
    let policy: ChatPolicy
}

extension Envelope {
    // The digest binds the original expiry even when admission capped the inbox deadline.
    func digest(sender: UUID) throws -> Data {
        var fields: [Any] = [sender.relayID, recipient, group?.expiresAt ?? expiresAt, kind,
                             packet.base64EncodedString(), (attachmentID as Any?) ?? NSNull(),
                             (ciphertext?.base64EncodedString() as Any?) ?? NSNull()]
        if let videoManifest {
            try videoManifest.validate()
            guard attachmentID == videoManifest.attachmentID.relayID, ciphertext == nil
            else { throw Relay.Failure.invalidResponse }
            let parts: [[Any]] = videoManifest.parts.map { [$0.index, $0.size, $0.digest.base64EncodedString()] }
            let tuple: [Any] = [1, videoManifest.attachmentID.relayID, parts]
            let json = try JSONSerialization.data(withJSONObject: tuple, options: .withoutEscapingSlashes)
            fields.append(Data(SHA256.hash(data: json)).base64EncodedString())
        }
        let bytes = try JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes)
        return Data(SHA256.hash(data: bytes))
    }
}
