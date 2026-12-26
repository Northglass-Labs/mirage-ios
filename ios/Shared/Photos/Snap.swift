import Foundation

enum Retention: String, Codable, CaseIterable, Sendable {
    /// A limited view: seen once, and once more by a replay until its chat is left.
    case replay
    case saved

    /// Up to Build 14 some snaps were sent as "once", without a replay. Here they are like the others.
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer(), name = try value.decode(String.self)
        guard let retention = Self(rawValue: name == "once" ? "replay" : name) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown retention")
        }
        self = retention
    }
}

// Authenticated inside the Signal message. Attachment ciphertext travels separately.
struct Snap: Codable, Sendable, Equatable {
    static let lifetimeMilliseconds: Int64 = 86_400_000

    let version: Int
    let groupID: UUID?
    let messageID: UUID
    let attachmentID: UUID
    let senderID: UUID
    let recipientID: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let mediaType: String
    let digest: Data
    /// Wherever this is stored, `contentKeys` in Vault.swift has to find it.
    let key: Data
    let seconds: Int?
    let retention: Retention
    let policy: ChatPolicy?
    let openToken: UUID?
    /// Its author's Mirage can be told that someone saved it. Only on what is sent into the chat, and never from Build 6.
    let takesSaveNotices: Bool?

    enum Failure: Error {
        case invalidDescriptor
    }

    init(senderID: UUID, recipientID: UUID, issuedAt: Int64,
         digest: Data, key: Data, seconds: Int? = 10, retention: Retention = .replay,
         messageID: UUID = UUID(), attachmentID: UUID = UUID(), policy: ChatPolicy? = nil,
         groupID: UUID? = nil, openToken: UUID? = nil) throws {
        let (expiresAt, overflow) = issuedAt.addingReportingOverflow(Self.lifetimeMilliseconds)
        guard !overflow else { throw Failure.invalidDescriptor }
        self.version = groupID == nil ? 1 : 2
        self.groupID = groupID
        self.openToken = openToken
        self.messageID = messageID
        self.attachmentID = attachmentID
        self.senderID = senderID
        self.recipientID = recipientID
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.mediaType = "image/jpeg"
        self.digest = digest
        self.key = key
        self.seconds = seconds
        self.retention = retention
        self.policy = retention == .saved ? policy ?? .initial : policy
        takesSaveNotices = retention == .saved ? true : nil
        try validate()
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        groupID = try values.decodeIfPresent(UUID.self, forKey: .groupID)
        messageID = try values.decode(UUID.self, forKey: .messageID)
        attachmentID = try values.decode(UUID.self, forKey: .attachmentID)
        senderID = try values.decode(UUID.self, forKey: .senderID)
        recipientID = try values.decode(UUID.self, forKey: .recipientID)
        issuedAt = try values.decode(Int64.self, forKey: .issuedAt)
        expiresAt = try values.decode(Int64.self, forKey: .expiresAt)
        mediaType = try values.decode(String.self, forKey: .mediaType)
        digest = try values.decode(Data.self, forKey: .digest)
        key = try values.decode(Data.self, forKey: .key)
        seconds = try values.decodeIfPresent(Int.self, forKey: .seconds)
        retention = try values.decode(Retention.self, forKey: .retention)
        policy = try values.decodeIfPresent(ChatPolicy.self, forKey: .policy)
        openToken = try values.decodeIfPresent(UUID.self, forKey: .openToken)
        takesSaveNotices = try values.decodeIfPresent(Bool.self, forKey: .takesSaveNotices)
        try validate()
    }

    /// The relay carries the picture beside the packet that this was in. One that went into a file is `picture`, and its
    /// envelope came without it.
    func fits(_ envelope: Envelope, picture: PictureDigest? = nil) -> Bool {
        guard attachmentID.relayID == envelope.attachmentID else { return false }
        if let picture {
            return envelope.ciphertext == nil && (29...PhotoCodec.maximumCiphertextBytes).contains(picture.count)
                && picture.sha256 == digest
        }
        guard let bytes = envelope.ciphertext else { return false }
        return (try? PhotoCodec.verifyDigest(bytes, expected: digest)) != nil
    }

    private func validate() throws {
        guard version == (groupID == nil ? 1 : 2), mediaType == "image/jpeg",
              digest.count == 32, key.count == 32,
              issuedAt >= 0, expiresAt > issuedAt,
              expiresAt - issuedAt <= Self.lifetimeMilliseconds else {
            throw Failure.invalidDescriptor
        }
        if let seconds, !(1...10).contains(seconds) {
            throw Failure.invalidDescriptor
        }
        guard (retention == .saved) == (policy != nil) else { throw Failure.invalidDescriptor }
        if let policy, groupID != nil {
            guard PolicyStamp(policy).valid, policy.revision > 0 || policy == .initial else {
                throw Failure.invalidDescriptor
            }
        } else if policy?.isValid(between: senderID, and: recipientID) == false {
            throw Failure.invalidDescriptor
        }
    }
}
