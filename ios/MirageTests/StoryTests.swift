import CryptoKit
import Foundation
import SignalKit
import UIKit
import XCTest
@testable import Mirage

final class StoryTests: XCTestCase {
    static func picture(_ width: Int = 1_080, _ height: Int = 1_920, noise: Bool = false) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        if noise {
            var random = SystemRandomNumberGenerator()
            let bytes = context.data!.bindMemory(to: UInt64.self, capacity: width * height / 2)
            for index in 0..<(width * height / 2) { bytes[index] = random.next() }
        } else {
            context.setFillColor(red: 0.6, green: 0.3, blue: 0.9, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return context.makeImage()!
    }

    private let sender = UUID(), recipient = UUID(), now: Int64 = 1_800_000_000_000

    private func manifest(_ sizes: [Int]) -> VideoManifest {
        VideoManifest(attachmentID: UUID(), parts: sizes.enumerated().map {
            .init(index: $0, size: $1, digest: Data(SHA256.hash(data: Data([UInt8($0)]))))
        })
    }

    private func story(_ content: StoryContent, sizes: [Int] = [500]) -> Story {
        Story(asset: UUID(), author: sender, message: UUID(), issuedAt: now, expiresAt: now + 86_400_000,
              manifest: manifest(sizes), key: Data(repeating: 1, count: 32), content: content)
    }

    private func check(_ packet: StoryPacket, delivery: UUID, manifest: VideoManifest? = nil, from: UUID? = nil,
                       to: UUID? = nil, at time: Int64? = nil) throws {
        try packet.validate(from: from ?? sender, to: to ?? recipient, delivery: delivery, manifest: manifest ?? packet.manifest,
                            relayExpiry: packet.expiresAt, now: time ?? now)
    }

    /// Adds friends whom this phone can really write to.
    nonisolated static func befriend(_ people: [UUID], withStories: Bool = true, in state: inout LocalState) throws {
        let me = try state.enrolled().card.id
        let bundles = try people.map { try SignalEngine(id: $0, records: .init(), pins: [:]).bootstrap() }
        let cards = zip(people, bundles).map { Card(id: $0, identityKey: $1.identityKey) }
        let engine = SignalEngine(id: me, records: state.records,
                                  pins: Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.identityKey) }))
        _ = try engine.bootstrap() // This phone may have no identity of its own yet.
        for bundle in bundles { try engine.establish(bundle) }
        state.records = try engine.records()
        for card in cards {
            state.contacts[card.id] = Contact(card: card, isFriend: true, localVerified: true, remoteVerified: true)
        }
        if withStories { state.storyPeers = (state.storyPeers ?? []).union(people) }
    }

    func testPacketOnlyCountsForItsDeliveryAndDay() throws {
        let delivery = UUID(), item = story(StoryContent(media: .photo, preview: Data([1])))
        let bytes = try StoryPacket(item, to: recipient, delivery: delivery).encode()
        let packet = try XCTUnwrap(StoryPacket.decode(bytes))
        try check(packet, delivery: delivery)
        let received = packet.story(asset: item.asset, until: item.expiresAt)
        XCTAssertEqual(received, item)
        XCTAssertThrowsError(try check(packet, delivery: UUID()))
        XCTAssertThrowsError(try check(packet, delivery: delivery, manifest: manifest([500])))
        XCTAssertThrowsError(try check(packet, delivery: delivery, from: UUID()))
        XCTAssertThrowsError(try check(packet, delivery: delivery, to: UUID()))
        XCTAssertThrowsError(try check(packet, delivery: delivery, at: now + 86_400_000))
        XCTAssertThrowsError(try check(packet, delivery: delivery, at: now - 400_000))
        XCTAssertNil(try StoryPacket.decode(Data("{}".utf8)))
    }

    func testContentHasLimits() throws {
        let video = StoryMedia.video(quality: .hd30, durationMS: 5_000, hasAudio: true), small = Data([1])
        func fits(_ content: StoryContent, _ size: Int = 100) -> Bool { (try? content.validate(clearSize: size)) != nil }
        XCTAssertTrue(fits(StoryContent(media: .photo, preview: small), 5_242_880))
        XCTAssertFalse(fits(StoryContent(media: .photo, preview: small), 5_242_881))
        XCTAssertFalse(fits(StoryContent(media: .photo, preview: small, caption: SnapCaption(text: "Hi", y: 0.5))))
        XCTAssertFalse(fits(StoryContent(media: .photo, preview: Data())))
        XCTAssertTrue(fits(StoryContent(media: .photo, preview: Data(count: 10_240))))
        XCTAssertFalse(fits(StoryContent(media: .photo, preview: Data(count: 10_241))))
        XCTAssertTrue(fits(StoryContent(media: video, preview: small, caption: SnapCaption(text: "Hi", y: 0.5)), 100_000_000))
        XCTAssertFalse(fits(StoryContent(media: video, preview: small), 100_000_001))
        XCTAssertFalse(fits(StoryContent(media: .video(quality: .uhd30, durationMS: 60_001, hasAudio: true), preview: small)))
        XCTAssertFalse(fits(StoryContent(media: .video(quality: .hd30, durationMS: 0, hasAudio: true), preview: small)))
    }

    /// The longest text and drawing, the biggest preview and the most parts, in a first message to someone.
    func testTheFullestStoryFitsOneMessage() throws {
        func point(_ step: Int, _ index: Int) -> CGPoint {
            let x = (step * 7_919 + index * 31) % 1_000, y = (step * 104_729 + index * 17) % 1_000
            return CGPoint(x: Double(x) / 1_000, y: Double(y) / 1_000)
        }
        var strokes: [SnapDrawing.Stroke] = []
        var fullest: SnapDrawing?
        for index in 0..<200 {
            strokes.append(SnapDrawing.Stroke(color: [255, 0, 0], width: 0.01, points: (0..<100).map { point($0, index) }))
            guard let next = SnapDrawing(strokes) else { break }
            fullest = next
        }
        let drawing = try XCTUnwrap(fullest)
        let caption = try XCTUnwrap(SnapCaption(text: String(repeating: "👩‍👩‍👧‍👦", count: 200), y: 0.5))
        let parts = Array(repeating: VideoManifest.partSize, count: 23) + [3_500_000]
        let item = story(StoryContent(media: .video(quality: .uhd30, durationMS: 28_000, hasAudio: true),
                                      preview: Data(repeating: 255, count: 10_240), caption: caption, drawing: drawing), sizes: parts)
        XCTAssertGreaterThan(try JSONEncoder().encode(drawing).count, 30_000)
        XCTAssertGreaterThan(caption.text.utf8.count, 4_000)
        let friend = SignalEngine(id: recipient, records: .init(), pins: [:]), bundle = try friend.bootstrap()
        let me = SignalEngine(id: sender, records: .init(), pins: [recipient: bundle.identityKey])
        _ = try me.bootstrap()
        try me.establish(bundle)
        let packet = try StoryPacket(item, to: recipient, delivery: UUID()).sealed(by: me, now: item.issuedAt)
        XCTAssertLessThan(packet.packet.count, 65_536)
    }

    func testPreviewIsSmallWhateverThePicture() throws {
        for image in [Self.picture(), Self.picture(noise: true), Self.picture(1_920, 1_080, noise: true)] {
            let jpeg = try PhotoCodec.preview(of: image, marks: SnapMarks(caption: SnapCaption(text: "Hello", y: 0.5)))
            XCTAssertLessThanOrEqual(jpeg.count, StoryContent.maximumPreviewBytes)
            let decoded = try PhotoCodec.preview(from: jpeg)
            XCTAssertLessThanOrEqual(max(decoded.width, decoded.height), PhotoCodec.previewEdge)
            XCTAssertEqual(Double(decoded.width) / Double(decoded.height), Double(image.width) / Double(image.height), accuracy: 0.05)
        }
        XCTAssertThrowsError(try PhotoCodec.preview(from: Data(repeating: 1, count: 50)))
        // Few bytes can claim any number of pixels.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let large = UIGraphicsImageRenderer(size: CGSize(width: 660, height: 200), format: format)
            .jpegData(withCompressionQuality: 0.3) { $0.fill(CGRect(x: 0, y: 0, width: 660, height: 200)) }
        XCTAssertLessThanOrEqual(large.count, StoryContent.maximumPreviewBytes)
        XCTAssertThrowsError(try PhotoCodec.preview(from: large))
    }

    func testBytesSealLikeAFileAndOpenAtOnce() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for count in [1, VideoManifest.clearPartSize, VideoManifest.clearPartSize + 5] {
            let bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 / 3) })
            let sealed = try VideoParts.seal(bytes, in: root, id: UUID())
            XCTAssertEqual(sealed.manifest.parts.count, count > VideoManifest.clearPartSize ? 2 : 1)
            XCTAssertEqual(try VideoParts.read(sealed, in: root, limit: count), bytes)
            XCTAssertThrowsError(try VideoParts.read(sealed, in: root, limit: count - 1))
        }
        XCTAssertThrowsError(try VideoParts.seal(Data(), in: root, id: UUID()))
    }

    /// contract/story.json, which other implementations read.
    func testPublicExample() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../contract/story.json")
        let contract = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let examples = try XCTUnwrap(contract["examples"] as? [String: NSDictionary])
        func example<T: Codable>(_ name: String, as type: T.Type) throws -> T {
            let body = try XCTUnwrap(examples[name])
            let value = try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: body))
            XCTAssertTrue(body.isEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))), name)
            return value
        }
        for name in ["photo", "video"] {
            let packet = try example(name, as: StoryPacket.self)
            try packet.validate(from: packet.sender, to: packet.recipient, delivery: packet.deliveryID, manifest: packet.manifest,
                                relayExpiry: packet.expiresAt, now: packet.issuedAt)
        }
        guard case .storyResponses(let responses) = try example("responses", as: ChatEvent.self).kind,
              case .storiesDeleted(let messages) = try example("deletion", as: ChatEvent.self).kind else { return XCTFail("Wrong kind") }
        XCTAssertEqual(responses.map(\.hearted), [true, false])
        XCTAssertEqual(messages.count, 1)
    }
}
