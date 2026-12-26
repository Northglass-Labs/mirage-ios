import Foundation

// The relay receives only this ciphertext inventory. All media fields stay inside Signal.
struct VideoManifest: Codable, Equatable, Sendable {
    struct Part: Codable, Equatable, Sendable {
        let index: Int
        let size: Int
        let digest: Data
    }

    static let maximumParts = 120
    static let partSize = 4 * 1024 * 1024
    static let overhead = 12 + 16 // AES-GCM nonce and tag
    static let clearPartSize = partSize - overhead

    @RelayID var attachmentID: UUID = UUID()
    let parts: [Part]

    /// Compute the authenticated clear length only after bounding each operand.
    @discardableResult
    func validate() throws -> Int {
        guard attachmentID.uuid.6 >> 4 == 4, attachmentID.uuid.8 >> 6 == 2,
              (1...Self.maximumParts).contains(parts.count) else {
            throw VideoDescriptor.Failure.invalidManifest
        }
        var digests = Set<Data>()
        var clearSize = 0
        for (index, part) in parts.enumerated() {
            guard part.index == index, part.size > Self.overhead, part.size <= Self.partSize,
                  index == parts.count - 1 || part.size == Self.partSize,
                  part.digest.count == 32, digests.insert(part.digest).inserted else {
                throw VideoDescriptor.Failure.invalidManifest
            }
            clearSize += part.size - Self.overhead
        }
        return clearSize
    }
}

extension VideoManifest {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        _attachmentID = try values.decode(RelayID.self, forKey: .attachmentID)
        var source = try values.nestedUnkeyedContainer(forKey: .parts)
        var bounded: [Part] = []
        while !source.isAtEnd {
            guard bounded.count < Self.maximumParts else { throw VideoDescriptor.Failure.invalidManifest }
            bounded.append(try source.decode(Part.self))
        }
        parts = bounded
        try validate()
    }
}

struct VideoDescriptor: Codable, Equatable, Sendable {
    enum Failure: Error { case invalidManifest, invalidDescriptor }

    let version: Int
    let manifest: VideoManifest
    /// Wherever this is stored, `contentKeys` in Vault.swift has to find it.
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
    /// Absent without text, so a clip for Build 6 looks as it always did.
    let caption: SnapCaption?
    /// Build 9 and older show the video without it.
    let drawing: SnapDrawing?
    /// As on a photo. A video that Build 6 queued was sealed then, so it never has this.
    let takesSaveNotices: Bool?

    init(manifest: VideoManifest, key: Data, sender: Card, recipient: Card, context: GroupMessageContext?,
         messageID: UUID, deliveryID: UUID, issuedAt: Int64, expiresAt: Int64, quality: VideoQuality,
         hasAudio: Bool, durationMS: Int, retention: Retention, playback: VideoPlayback, policy: ChatPolicy?,
         openToken: UUID? = nil, caption: SnapCaption? = nil, drawing: SnapDrawing? = nil) {
        version = 1
        self.caption = caption
        self.drawing = drawing
        takesSaveNotices = retention == .saved ? true : nil
        self.openToken = openToken
        self.manifest = manifest
        self.key = key
        self.sender = sender
        self.recipient = recipient
        self.context = context
        self.messageID = messageID
        self.deliveryID = deliveryID
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        mediaType = "video/mp4"
        codec = "hevc"
        dynamicRange = "sdr"
        self.quality = quality
        width = quality.width
        height = quality.height
        fps = quality.fps
        bitRate = quality.bitRate
        self.hasAudio = hasAudio
        audioCodec = hasAudio ? "aac" : nil
        audioBitRate = hasAudio ? VideoQuality.audioBitRate : nil
        self.durationMS = durationMS
        self.retention = retention
        self.playback = playback
        self.policy = policy
    }

    func validate(sender: Card, recipient: Card, context: GroupMessageContext?, now: Int64) throws {
        guard version == 1, key.count == 32,
              self.sender == sender, self.recipient == recipient, sender.id != recipient.id,
              sender.identityKey.count == 33, recipient.identityKey.count == 33,
              sender.identityKey != recipient.identityKey, self.context == context,
              now >= 0, now <= Int64.max - 300_000,
              try ChatPacket.checkWindow(issuedAt: issuedAt, expiresAt: expiresAt, relayExpiry: expiresAt, now: now),
              mediaType == "video/mp4", codec == "hevc", dynamicRange == "sdr",
              width == quality.width, height == quality.height, fps == quality.fps, bitRate == quality.bitRate,
              audioCodec == (hasAudio ? "aac" : nil), audioBitRate == (hasAudio ? VideoQuality.audioBitRate : nil),
              (1...quality.maximumDurationMS).contains(durationMS), (retention == .saved) == (policy != nil)
        else { throw Failure.invalidDescriptor }
        if let context {
            guard context.messageID == messageID, context.sender.card == sender, context.owner.card == recipient,
                  context.sender.period != context.owner.period, context.revision <= PolicyStamp.maximumRevision,
                  context.sender.startRevision > 0, context.owner.startRevision > 0,
                  max(context.sender.startRevision, context.owner.startRevision) <= context.revision
            else { throw Failure.invalidDescriptor }
            if let policy {
                guard PolicyStamp(policy).valid, policy.revision > 0 || policy == .initial
                else { throw Failure.invalidDescriptor }
            }
        } else if policy?.isValid(between: sender.id, and: recipient.id) == false {
            throw Failure.invalidDescriptor
        }
        try manifest.validate()
    }
}
