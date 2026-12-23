import Foundation
import XCTest
@testable import Mirage

/// What Build 6 reads and writes inside Signal. Copied from it, so don't update these.
enum Build6 {
    struct Snap: Codable {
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
        let key: Data
        let seconds: Int?
        let retention: Retention
        let policy: ChatPolicy?
        let openToken: UUID?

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
            try validate()
        }

        private func validate() throws {
            guard version == (groupID == nil ? 1 : 2), mediaType == "image/jpeg",
                  digest.count == 32, key.count == 32,
                  issuedAt >= 0, expiresAt > issuedAt,
                  expiresAt - issuedAt <= 86_400_000 else {
                throw Mirage.Snap.Failure.invalidDescriptor
            }
            if let seconds, !(1...10).contains(seconds) {
                throw Mirage.Snap.Failure.invalidDescriptor
            }
            guard (retention == .saved) == (policy != nil) else { throw Mirage.Snap.Failure.invalidDescriptor }
            if let policy, groupID != nil {
                guard PolicyStamp(policy).valid, policy.revision > 0 || policy == .initial else {
                    throw Mirage.Snap.Failure.invalidDescriptor
                }
            } else if policy?.isValid(between: senderID, and: recipientID) == false {
                throw Mirage.Snap.Failure.invalidDescriptor
            }
        }
    }

    struct GroupPacket: Codable {
        enum Payload: Codable {
            case text(String, ChatPolicy)
            case photo(Snap)
        }

        let version: Int
        let context: GroupMessageContext
        let deliveryID: UUID
        let issuedAt: Int64
        let expiresAt: Int64
        let payload: Payload
    }

    struct VideoDescriptor: Codable {
        let version: Int
        let manifest: VideoManifest
        let key: Data
        let sender: Card
        let recipient: Card
        let context: GroupMessageContext?
        @RelayID var messageID: UUID
        @RelayID var deliveryID: UUID
        let issuedAt: Int64
        let expiresAt: Int64
        let mediaType: String
        let codec: String
        let dynamicRange: String
        let quality: VideoQuality
        let width: Int
        let height: Int
        let fps: Int
        let bitRate: Int
        let hasAudio: Bool
        let audioCodec: String?
        let audioBitRate: Int?
        let durationMS: Int
        let retention: Retention
        let playback: VideoPlayback
        let policy: ChatPolicy?
        let openToken: UUID?
    }

    /// The payload as Build 6 would have written it.
    static func encode<T: Codable>(_ value: some Encodable, as type: T.Type) throws -> Data {
        try JSONEncoder().encode(JSONDecoder().decode(type, from: JSONEncoder().encode(value)))
    }

    /// Build 6 reads a payload from the wire, and the mark is all that it leaves out.
    static func assertReads<T: Codable>(_ payload: Data, as type: T.Type, marked: Bool, _ name: String) throws {
        let mark = "takesSaveNotices"
        XCTAssertEqual(String(decoding: payload, as: UTF8.self).contains("\"\(mark)\":true"), marked, name)
        let read = try JSONEncoder().encode(JSONDecoder().decode(type, from: payload))
        let sent = rewrite(try JSONSerialization.jsonObject(with: payload)) { $0.filter { $0.key != mark } }
        XCTAssertEqual(try JSONSerialization.jsonObject(with: read) as? NSDictionary, sent as? NSDictionary, name)
    }
}

/// Change every set of fields, however deep it is.
private func rewrite(_ value: Any, _ change: ([String: Any]) -> [String: Any]) -> Any {
    if let list = value as? [Any] { return list.map { rewrite($0, change) } }
    guard let fields = value as? [String: Any] else { return value }
    return change(fields).mapValues { rewrite($0, change) }
}

extension LocalState {
    /// What this version makes of a vault that another one stored.
    func rewritten(_ change: ([String: Any]) -> [String: Any]) throws -> LocalState {
        let fields = rewrite(try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(self), format: nil), change)
        return try PropertyListDecoder().decode(LocalState.self, from:
            PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0))
    }

    /// Remove fields that an older version didn't have.
    func without(_ added: Set<String>) throws -> LocalState {
        try rewritten { $0.filter { !added.contains($0.key) } }
    }
}
