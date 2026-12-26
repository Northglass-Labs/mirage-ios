import Foundation
import SignalKit

/// The Signal message that unlocks a story for one friend. It names nobody else who gets it.
struct StoryPacket: Codable, Sendable {
    private static let prefix = Data("mirage-story-v1\0".utf8)

    let manifest: VideoManifest
    let key: Data
    let sender: UUID
    let recipient: UUID
    let messageID: UUID
    let deliveryID: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let content: StoryContent

    init(_ story: Story, to recipient: UUID, delivery: UUID) {
        manifest = story.manifest
        key = story.key
        sender = story.author
        self.recipient = recipient
        messageID = story.message
        deliveryID = delivery
        issuedAt = story.issuedAt
        expiresAt = story.expiresAt
        content = story.content
    }

    func encode() throws -> Data {
        let encoder = JSONEncoder()
        // Otherwise a picture or drawing could take up to twice its room.
        encoder.outputFormatting = .withoutEscapingSlashes
        return try Self.prefix + encoder.encode(self)
    }

    static func decode(_ bytes: Data) throws -> Self? {
        guard bytes.starts(with: prefix) else { return nil }
        return try JSONDecoder().decode(Self.self, from: bytes.dropFirst(prefix.count))
    }

    func validate(from sender: UUID, to recipient: UUID, delivery: UUID, manifest: VideoManifest,
                  relayExpiry: Int64, now: Int64) throws {
        guard self.sender == sender, self.recipient == recipient, sender != recipient, key.count == 32,
              ChatPacket.lastsOneDay(issuedAt: issuedAt, expiresAt: expiresAt)
        else { throw VideoDescriptor.Failure.invalidDescriptor }
        guard deliveryID == delivery, self.manifest == manifest,
              try ChatPacket.checkWindow(issuedAt: issuedAt, expiresAt: expiresAt, relayExpiry: relayExpiry, now: now)
        else { throw MismatchedPacket() }
        try content.validate(clearSize: manifest.validate())
    }

    func sealed(by engine: SignalEngine, now: Int64) throws -> ControlPacket {
        let packet = try engine.seal(encode(), to: recipient, now: now)
        guard (1...65_536).contains(packet.bytes.count) else { throw Relay.Failure.status(413) }
        return ControlPacket(packet)
    }

    /// `asset` is new, as for every download.
    func story(asset: UUID, until end: Int64) -> Story {
        Story(asset: asset, author: sender, message: messageID, issuedAt: issuedAt, expiresAt: end,
              manifest: manifest, key: key, content: content)
    }
}
