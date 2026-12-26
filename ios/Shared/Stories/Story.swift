import Foundation

/// What a story shows. A photo's text and drawing are part of its picture.
enum StoryMedia: Codable, Equatable, Sendable {
    case photo
    case video(quality: VideoQuality, durationMS: Int, hasAudio: Bool)
}

struct StoryContent: Codable, Equatable, Sendable {
    /// Beside the longest text and drawing, the picture still fits one message.
    static let maximumPreviewBytes = 10_240

    let media: StoryMedia
    /// A small JPEG, for the time before the story itself has loaded.
    let preview: Data
    var caption: SnapCaption?
    var drawing: SnapDrawing?

    func validate(clearSize: Int) throws {
        guard (1...Self.maximumPreviewBytes).contains(preview.count) else { throw VideoDescriptor.Failure.invalidDescriptor }
        let fits = switch media {
        case .photo: caption == nil && drawing == nil && clearSize <= PhotoCodec.maximumJPEGBytes
        case let .video(quality, duration, _):
            clearSize <= VideoLimit.ultraBytes && (1...quality.maximumDurationMS).contains(duration)
        }
        guard fits else { throw VideoDescriptor.Failure.invalidDescriptor }
    }

    var metadata: VideoMetadata? {
        guard case let .video(quality, duration, audio) = media else { return nil }
        return VideoMetadata(quality: quality, durationMS: duration, hasAudio: audio, caption: caption, drawing: drawing)
    }
}

/// What someone did with a story. Only its author learns this.
struct StoryResponse: Codable, Equatable, Sendable {
    let message: UUID
    /// Missing if they don't tell when they view stories.
    var watchedAt: Int64?
    var hearted = false
    /// The highest one counts, in whatever order they arrive.
    var revision: UInt64 = 0
}

/// A photo or video that friends can watch for a day. It is never part of a chat.
struct Story: Codable, Equatable, Identifiable, Sendable {
    static let friendLimit = 50

    /// The key of its files on this phone.
    private(set) var asset: UUID
    let author: UUID
    let message: UUID
    let issuedAt: Int64
    let expiresAt: Int64
    let manifest: VideoManifest
    /// Wherever this is stored, `contentKeys` in Vault.swift has to find it.
    let key: Data
    let content: StoryContent

    /// When this phone's owner first saw it.
    var seenAt: Int64?
    /// What its author was told, or will be.
    var response: StoryResponse?
    /// A video loads once someone wants to watch it.
    var wanted: Bool?

    /// Only on your own: who gets it, and what they did.
    var recipients: [UUID: SendStatus]?
    var responses: [UUID: StoryResponse]?

    var id: ItemReference { reference }
    var reference: ItemReference { ItemReference(author: author, message: message) }
    var posted: Date { Date(timeIntervalSince1970: Double(issuedAt) / 1000) }
    var ends: Date { Date(timeIntervalSince1970: Double(expiresAt) / 1000) }
    var isPhoto: Bool { content.media == .photo }
    var hearted: Bool { response?.hearted == true }
    var sealed: SealedVideo { SealedVideo(manifest: manifest, key: key, assetID: asset) }
    /// Loads without being asked for.
    var loads: Bool { isPhoto || wanted == true }

    init(asset: UUID, author: UUID, message: UUID, issuedAt: Int64, expiresAt: Int64, manifest: VideoManifest,
         key: Data, content: StoryContent, recipients: [UUID: SendStatus]? = nil) {
        self.asset = asset
        self.author = author
        self.message = message
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.manifest = manifest
        self.key = key
        self.content = content
        self.recipients = recipients
    }

    fileprivate func moved(to asset: UUID) -> Story {
        var copy = self
        copy.asset = asset
        return copy
    }
}

/// These stay on this iPhone.
struct StorySettings: Codable, Equatable, Sendable {
    /// Friends who don't get your stories, and people who didn't when they were friends. Everybody else does,
    /// new friends too.
    var excluded: Set<UUID> = []
    /// You don't tell when you view stories, and don't see who viewed yours.
    var hidesViews = false
    var hidesInChats = false
}

extension LocalState {
    /// Someone whose story can be on this phone's screen now.
    func canWatch(_ story: Story) -> Bool {
        story.author == account?.card.id || canMessage(story.author, in: .direct(story.author))
    }

    func story(_ reference: ItemReference) -> Story? {
        stories.values.first { $0.author == reference.author && $0.message == reference.message }
    }

    /// Takes a story and its files off this phone. One still on its way out goes no further.
    mutating func removeStory(_ asset: UUID, now: Int64) {
        guard stories[asset] != nil else { return }
        stories[asset] = nil
        if videoOutbox[asset] != nil { failVideo(asset, now: now) }
        if let incoming = videoInbox[asset] {
            // Its message can't be opened twice, so the relay's copy is finished with.
            receipts[incoming.receipt] = incoming.envelope.expiresAt
            discardDownload(asset)
        }
        videoAssets[asset] = nil
    }

    /// Bad parts are downloaded again under a new local ID.
    mutating func moveStory(_ asset: UUID, to next: UUID) {
        stories[next] = stories.removeValue(forKey: asset)?.moved(to: next)
    }

    /// Returns when the next one ends.
    mutating func sweepStories(now: Int64) -> Int64? {
        for (asset, story) in stories where story.expiresAt <= now { removeStory(asset, now: now) }
        return stories.values.map(\.expiresAt).min()
    }

    /// Everything between these two people goes, on this phone only. Someone who was left out stays left out,
    /// in case they are added again.
    mutating func removeStories(with peer: UUID, now: Int64) {
        for (asset, story) in stories {
            if story.author == peer { removeStory(asset, now: now) }
            else {
                stories[asset]?.recipients?[peer] = nil
                stories[asset]?.responses?[peer] = nil
                dropFromStory(asset, peer)
            }
        }
    }
}
