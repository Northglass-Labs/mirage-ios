import XCTest
@testable import Mirage

@MainActor
final class VideoDescriptorTests: XCTestCase {
    private let sender = Card(id: UUID(), identityKey: Data(repeating: 1, count: 33))
    private let recipient = Card(id: UUID(), identityKey: Data(repeating: 2, count: 33))
    private let message = UUID()
    private let issuedAt: Int64 = 1_000_000

    private func part(_ index: Int, _ size: Int) -> VideoManifest.Part {
        .init(index: index, size: size, digest: Data(repeating: UInt8(index), count: 32))
    }

    private func descriptor(quality: VideoQuality = .uhd30, audio: Bool = true,
                            context: GroupMessageContext? = nil, retention: Retention = .replay,
                            policy: ChatPolicy? = nil, durationMS: Int = 60_000,
                            caption: SnapCaption? = nil) -> VideoDescriptor {
        VideoDescriptor(manifest: VideoManifest(parts: [part(0, 4_194_304), part(1, 29)]),
                        key: Data(repeating: 3, count: 32), sender: sender, recipient: recipient,
                        context: context, messageID: message, deliveryID: UUID(),
                        issuedAt: issuedAt, expiresAt: 87_400_000, quality: quality,
                        hasAudio: audio, durationMS: durationMS, retention: retention,
                        playback: .once, policy: policy, caption: caption)
    }

    func testQualityAndDescriptorBounds() throws {
        XCTAssertEqual(VideoQuality.uhd30.fps, 30)
        XCTAssertEqual(VideoQuality.hd60.fps, 60)
        XCTAssertEqual(VideoQuality.uhd30.width, 3840)
        XCTAssertEqual(VideoQuality.uhd30.height, 2160)
        XCTAssertEqual(VideoQuality.uhd30.bitRate, 28_000_000)
        XCTAssertEqual(VideoQuality.hd60.width, 1920)
        XCTAssertEqual(VideoQuality.hd60.height, 1080)
        XCTAssertEqual(VideoQuality.hd60.bitRate, 12_000_000)
        XCTAssertEqual(VideoQuality.hd30.width, 1920)
        XCTAssertEqual(VideoQuality.hd30.height, 1080)
        XCTAssertEqual(VideoQuality.hd30.fps, 30)
        XCTAssertEqual(VideoQuality.hd30.bitRate, 8_000_000)
        XCTAssertEqual(VideoQuality.audioBitRate, 128_000)
        for quality in VideoQuality.allCases {
            let video = descriptor(quality: quality, audio: quality == .uhd30)
            let data = try JSONEncoder().encode(video)
            let decoded = try JSONDecoder().decode(VideoDescriptor.self, from: data)
            XCTAssertEqual(decoded, video)
            try decoded.validate(sender: sender, recipient: recipient, context: nil, now: issuedAt)
            XCTAssertEqual(try decoded.manifest.validate(), 4_194_277)
        }
    }

    // A Build 6 phone refuses either older format past a minute.
    func testOnly1080pAt30MayPassAMinute() throws {
        func check(_ quality: VideoQuality, _ durationMS: Int) throws {
            try descriptor(quality: quality, durationMS: durationMS)
                .validate(sender: sender, recipient: recipient, context: nil, now: issuedAt)
        }
        try check(.hd30, 480_000)
        try check(.hd30, 7_200_000)
        XCTAssertThrowsError(try check(.hd30, 7_200_001))
        for older in [VideoQuality.uhd30, .hd60] {
            XCTAssertEqual(older.maximumDurationMS, 60_000)
            try check(older, 60_000)
            XCTAssertThrowsError(try check(older, 60_001))
        }
    }

    func testManifestRejectsGapsTruncationAndOverruns() throws {
        let full = (0..<120).map { part($0, 4_194_304) }
        XCTAssertEqual(try VideoManifest(parts: full).validate(), 503_313_120)
        XCTAssertEqual(try JSONDecoder().decode(VideoManifest.self, from: JSONEncoder().encode(
            VideoManifest(parts: full))).parts.count, 120)
        let invalid: [[VideoManifest.Part]] = [
            [], [part(0, 28)], [part(0, 4_194_305)], [part(0, .max)], [part(0, 29), part(1, 29)],
            [full[0], part(2, 29)], [full[0], full[0]], [full[1], full[0]], full + [part(120, 29)],
            [.init(index: 0, size: 29, digest: Data(count: 31))],
            [full[0], .init(index: 1, size: 29, digest: full[0].digest)]
        ]
        for parts in invalid {
            let manifest = VideoManifest(parts: parts)
            XCTAssertThrowsError(try manifest.validate())
            let encoded = try JSONEncoder().encode(manifest)
            XCTAssertThrowsError(try JSONDecoder().decode(VideoManifest.self, from: encoded))
        }
        let wrongVersion = UUID(uuidString: "00000000-0000-1000-8000-000000000001")!
        XCTAssertThrowsError(try VideoManifest(attachmentID: wrongVersion, parts: full).validate())
    }

    func testRejectMismatchedVideoContext() throws {
        let group = GroupMessageContext(groupID: UUID(), revision: 2, messageID: message,
                                        sender: GroupMember(card: sender, period: UUID()),
                                        owner: GroupMember(card: recipient, period: UUID(), startRevision: 2))
        let other = GroupMessageContext(groupID: UUID(), revision: 2, messageID: message,
                                        sender: group.sender, owner: group.owner)
        let saved = descriptor(context: group, retention: .saved, policy: .initial)
        try saved.validate(sender: sender, recipient: recipient, context: group, now: 87_399_999)
        XCTAssertThrowsError(try saved.validate(sender: sender, recipient: recipient, context: other, now: issuedAt))
        XCTAssertThrowsError(try saved.validate(sender: sender, recipient: recipient, context: nil, now: issuedAt))
        XCTAssertThrowsError(try saved.validate(sender: sender, recipient: recipient, context: group, now: 87_400_000))
        let wrongMessage = GroupMessageContext(groupID: group.groupID, revision: 2, messageID: UUID(),
                                               sender: group.sender, owner: group.owner)
        let stale = GroupMessageContext(groupID: group.groupID, revision: 1, messageID: message,
                                        sender: group.sender, owner: group.owner)
        for invalid in [wrongMessage, stale] {
            XCTAssertThrowsError(try descriptor(context: invalid).validate(
                sender: sender, recipient: recipient, context: invalid, now: issuedAt))
        }
        let changed = Card(id: recipient.id, identityKey: Data(repeating: 4, count: 33))
        let direct = descriptor()
        XCTAssertThrowsError(try direct.validate(sender: sender, recipient: changed, context: nil, now: issuedAt))
        XCTAssertThrowsError(try direct.validate(sender: recipient, recipient: sender, context: nil, now: issuedAt))
        XCTAssertThrowsError(try direct.validate(sender: sender, recipient: recipient, context: group, now: issuedAt))
        let badTimer = ChatPolicy(duration: .never, revision: 0, author: nil)
        let badGroup = descriptor(context: group, retention: .saved, policy: badTimer)
        XCTAssertThrowsError(try badGroup.validate(sender: sender, recipient: recipient, context: group, now: issuedAt))
        let stranger = ChatPolicy(duration: .oneHour, revision: 1, author: UUID())
        for bad in [descriptor(retention: .saved, policy: stranger), descriptor(retention: .saved),
                    descriptor(retention: .replay, policy: .initial)] {
            XCTAssertThrowsError(try bad.validate(sender: sender, recipient: recipient, context: nil, now: issuedAt))
        }
    }

    func testRejectMalformedVideoFields() throws {
        let encoded = try JSONEncoder().encode(descriptor())
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let invalid: [String: Any] = [
            "version": 2, "durationMS": 60_001, "playback": "repeat", "codec": "avc", "mediaType": "video/mov",
            "width": 1920, "height": 1080, "fps": 60, "bitRate": 12_000_000,
            "hasAudio": false, "audioCodec": "mp3", "audioBitRate": 64_000, "dynamicRange": "hdr",
            "key": Data(count: 31).base64EncodedString(), "expiresAt": 87_400_001
        ]
        for (field, value) in invalid {
            var changed = fields
            changed[field] = value
            let data = try JSONSerialization.data(withJSONObject: changed)
            XCTAssertThrowsError(try JSONDecoder().decode(VideoDescriptor.self, from: data)
                .validate(sender: sender, recipient: recipient, context: nil, now: issuedAt), field)
        }
    }

    func testCaptionIsAnExtraFieldOnlyWhenThereIsOne() throws {
        func fields(_ video: VideoDescriptor) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(video)) as? [String: Any])
        }
        let plain = try fields(descriptor(retention: .saved, policy: .initial))
        // What Build 6 sends and reads, and the mark that it ignores.
        XCTAssertEqual(Set(plain.keys), [
            "version", "manifest", "key", "sender", "recipient", "messageID", "deliveryID", "issuedAt", "expiresAt",
            "mediaType", "codec", "dynamicRange", "quality", "width", "height", "fps", "bitRate", "hasAudio",
            "audioCodec", "audioBitRate", "durationMS", "retention", "playback", "policy", "takesSaveNotices"
        ])
        XCTAssertNil(try fields(descriptor())["takesSaveNotices"], "Only on what is sent into the chat")
        let caption = try XCTUnwrap(SnapCaption(text: "Hello 🌙", y: 0.25))
        let video = descriptor(retention: .saved, policy: .initial, caption: caption)
        let captioned = try fields(video)
        XCTAssertEqual(Set(captioned.keys).subtracting(plain.keys), ["caption"])
        XCTAssertEqual(captioned["version"] as? Int, 1)
        let decoded = try JSONDecoder().decode(VideoDescriptor.self, from: JSONEncoder().encode(video))
        XCTAssertEqual(decoded, video)
        XCTAssertEqual(decoded.caption, caption)
        try decoded.validate(sender: sender, recipient: recipient, context: nil, now: issuedAt)
        XCTAssertEqual(try PropertyListDecoder().decode(VideoDescriptor.self, from: PropertyListEncoder().encode(video)), video)
        let old = try JSONDecoder().decode(VideoDescriptor.self, from: JSONSerialization.data(withJSONObject: plain))
        XCTAssertNil(old.caption)

        let invalid: [Any] = [
            ["text": "", "y": 0.5], ["text": "Hi", "y": 1.5], ["text": "Hi", "y": -0.5], ["text": "Hi"], ["y": 0.5],
            ["text": String(repeating: "a", count: 8_193), "y": 0.5], "Hi"
        ]
        for value in invalid {
            var changed = plain
            changed["caption"] = value
            let data = try JSONSerialization.data(withJSONObject: changed)
            XCTAssertThrowsError(try JSONDecoder().decode(VideoDescriptor.self, from: data), "\(value)")
        }
    }

    func testQualityStoredByBuild6StillLoads() throws {
        let fields = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(LocalState()), format: nil)
        for stored in ["hd60", "uhd30"] {
            var old = try XCTUnwrap(fields as? [String: Any])
            old["videoQuality"] = stored
            old["friendRequestName"] = "River"
            let data = try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0)
            let state = try PropertyListDecoder().decode(LocalState.self, from: data)
            XCTAssertEqual(state.videoQuality?.rawValue, stored)
            XCTAssertEqual(state.friendRequestName, "River")
        }
    }

    func testVideoMarkersStayUnreadAndOnlySavedCopiesAreDeletableWhenBlocked() throws {
        var state = LocalState()
        let savedID = UUID()
        for retention in Retention.allCases {
            let id = retention == .saved ? savedID : UUID()
            state.record(.video(retention: retention, playback: .loop, durationMS: 2_500),
                         id: id, peer: sender.id, issuedAt: issuedAt, outgoing: false,
                         policy: retention == .saved ? .initial : nil)
            var item = try XCTUnwrap(state.history[id])
            XCTAssertFalse(item.inline)
            XCTAssertEqual(ChatActivity([item])?.label, "New video")
            item.seenAt = Date()
            XCTAssertEqual(ChatActivity([item])?.label, "Video received")
            item.status = .sent
            XCTAssertEqual(ChatActivity([item])?.label, "Video sent")
            item.openedBy = [sender.id]
            XCTAssertEqual(ChatActivity([item])?.label, "Video opened")
        }
        XCTAssertEqual(Inbox(state).blockedCopies(for: .direct(sender.id)).map(\.id), [savedID])
    }
}
