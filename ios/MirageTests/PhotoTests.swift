import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Mirage

final class PhotoTests: XCTestCase {
    func testOnlyReviewedPixelsAreSent() throws {
        let source = try portraitJPEG()
        let frame = CGSize(width: 402, height: 874)
        let rendered = try PhotoCodec.render(PhotoCodec.prepare(source, framing: frame))
        XCTAssertEqual(rendered.height, PhotoCodec.maximumEdge)
        XCTAssertEqual(Double(rendered.width), Double(rendered.height) * 402 / 874, accuracy: 1)
        XCTAssertGreaterThan(try pixel(rendered, y: rendered.height / 4)[0], 220)
        XCTAssertGreaterThan(try pixel(rendered, y: rendered.height * 3 / 4)[2], 220)
        XCTAssertThrowsError(try PhotoCodec.prepare(source, framing: .zero))
    }

    func testPortraitRoundTrip() throws {
        let source = try portraitJPEG()
        let sourceImage = try XCTUnwrap(CGImageSourceCreateWithData(source as CFData, nil))
        let sourceMetadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(sourceImage, 0, nil) as? [String: Any])
        XCTAssertEqual(sourceMetadata[kCGImagePropertyPixelWidth as String] as? Int, 3000)
        XCTAssertEqual(sourceMetadata[kCGImagePropertyPixelHeight as String] as? Int, 2000)
        XCTAssertEqual(sourceMetadata[kCGImagePropertyOrientation as String] as? Int, 6)
        XCTAssertNotNil(sourceMetadata[kCGImagePropertyGPSDictionary as String])
        let tiff = try XCTUnwrap(sourceMetadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any])
        XCTAssertEqual(tiff[kCGImagePropertyTIFFModel as String] as? String, "Synthetic camera")
        XCTAssertEqual(try jfifThumbnailSize(source), [2, 2])

        let first = try PhotoCodec.prepare(source)
        let second = try PhotoCodec.prepare(source)
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertNotEqual(first.ciphertext.prefix(12), second.ciphertext.prefix(12))
        XCTAssertEqual(first.key.count, 32)
        XCTAssertEqual(first.digest, Data(SHA256.hash(data: first.ciphertext)))

        let rendered = try PhotoCodec.render(first)
        XCTAssertEqual(rendered.height, 2048)
        XCTAssertGreaterThan(rendered.height, rendered.width)
        let top = try pixel(rendered, y: rendered.height / 4)
        let bottom = try pixel(rendered, y: rendered.height * 3 / 4)
        // EXIF orientation 6 rotates the red left half to the top.
        XCTAssertGreaterThan(top[0], 220)
        XCTAssertLessThan(top[2], 35)
        XCTAssertGreaterThan(bottom[2], 220)
        XCTAssertLessThan(bottom[0], 35)

        let jpeg = try AES.GCM.open(AES.GCM.SealedBox(combined: first.ciphertext),
                                    using: SymmetricKey(data: first.key))
        XCTAssertLessThanOrEqual(jpeg.count, 5 * 1024 * 1024)
        let cleanImage = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(cleanImage) as String?, UTType.jpeg.identifier)
        let metadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(cleanImage, 0, nil) as? [String: Any])
        let metadataKeys = Set(metadata.keys)
        let forbiddenKeys = Set([kCGImagePropertyGPSDictionary, kCGImagePropertyExifDictionary,
                                 kCGImagePropertyTIFFDictionary, kCGImagePropertyExifAuxDictionary,
                                 kCGImagePropertyIPTCDictionary, kCGImagePropertyOrientation].map { $0 as String })
        XCTAssertTrue(metadataKeys.isDisjoint(with: forbiddenKeys), "\(metadata)")
        XCTAssertEqual(try jfifThumbnailSize(jpeg), [0, 0])
    }

    func testASnapThatBuild14SealedAsViewOnceIsALimitedView() throws {
        let snap = try Snap(senderID: UUID(), recipientID: UUID(), issuedAt: 1_800_000_000_000,
                            digest: Data(repeating: 1, count: 32), key: Data(repeating: 2, count: 32), retention: .replay)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snap)) as? [String: Any])
        XCTAssertEqual(fields["retention"] as? String, "replay", "Build 14 reads this too")
        fields["retention"] = "once"
        let sealed = try JSONSerialization.data(withJSONObject: fields)
        XCTAssertEqual(try JSONDecoder().decode(Snap.self, from: sealed), snap)
        let marker = ChatItem.Content.video(retention: .replay, playback: .once, durationMS: 1_000)
        let stored = String(decoding: try JSONEncoder().encode(marker), as: UTF8.self)
            .replacingOccurrences(of: "\"replay\"", with: "\"once\"")
        XCTAssertEqual(try JSONDecoder().decode(ChatItem.Content.self, from: Data(stored.utf8)), marker)
        XCTAssertEqual(Retention.allCases.map(\.rawValue), ["replay", "saved"])
        XCTAssertThrowsError(try JSONDecoder().decode([Retention].self, from: Data(#"["twice"]"#.utf8)))
    }

    func testRejectInvalidPhoto() throws {
        let source = try portraitJPEG()
        var largeCapture = source
        largeCapture.append(Data(repeating: 0, count: 5 * 1024 * 1024 + 1 - source.count))
        XCTAssertEqual(try PhotoCodec.render(PhotoCodec.prepare(largeCapture)).height, 2048)
        let oversized = Data(repeating: 0, count: 32 * 1024 * 1024 + 1)
        XCTAssertThrowsError(try PhotoCodec.prepare(oversized)) {
            guard case PhotoCodec.Failure.invalidSize = $0 else {
                return XCTFail("Expected size rejection")
            }
        }
        let first = try PhotoCodec.prepare(source)
        let second = try PhotoCodec.prepare(source)
        let swapped = SealedPhoto(ciphertext: first.ciphertext, digest: second.digest, key: first.key)
        XCTAssertThrowsError(try PhotoCodec.render(swapped))

        var changed = first.ciphertext
        changed[changed.index(before: changed.endIndex)] ^= 1
        let tampered = SealedPhoto(ciphertext: changed, digest: Data(SHA256.hash(data: changed)), key: first.key)
        XCTAssertThrowsError(try PhotoCodec.render(tampered))
        let tooWide = try seal(source)
        XCTAssertThrowsError(try PhotoCodec.render(tooWide)) {
            guard case PhotoCodec.Failure.invalidSize = $0 else {
                return XCTFail("Expected dimension rejection")
            }
        }
        let tooLarge = try seal(largeCapture)
        XCTAssertThrowsError(try PhotoCodec.render(tooLarge))
        let garbage = try seal(Data("garbage".utf8))
        XCTAssertThrowsError(try PhotoCodec.render(garbage))
        let pngBytes = NSMutableData()
        let pngDestination = try XCTUnwrap(CGImageDestinationCreateWithData(
            pngBytes, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(pngDestination, try PhotoCodec.render(first), nil)
        XCTAssertTrue(CGImageDestinationFinalize(pngDestination))
        let sealedPNG = try seal(pngBytes as Data)
        XCTAssertThrowsError(try PhotoCodec.render(sealedPNG))

        let snap = try Snap(senderID: UUID(), recipientID: UUID(), issuedAt: 1_800_000_000_000,
                            digest: first.digest, key: first.key)
        let encoded = try JSONEncoder().encode(snap)
        let roundTrip = try JSONDecoder().decode(Snap.self, from: encoded)
        XCTAssertEqual(roundTrip, snap)
        XCTAssertEqual(roundTrip.expiresAt - roundTrip.issuedAt, 86_400_000)
        XCTAssertEqual(roundTrip.seconds, 10)
        XCTAssertEqual(roundTrip.retention, .replay)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(json["ciphertext"])
        let anotherSnap = try Snap(senderID: snap.senderID, recipientID: snap.recipientID,
                                   issuedAt: snap.issuedAt, digest: second.digest, key: second.key)
        XCTAssertNotEqual(snap.messageID, anotherSnap.messageID)
        XCTAssertNotEqual(snap.attachmentID, anotherSnap.attachmentID)
        XCTAssertThrowsError(try Snap(senderID: snap.senderID, recipientID: snap.recipientID,
                                      issuedAt: Int64.max, digest: first.digest, key: first.key))

        for (field, value) in [
            ("retention", "unknown" as Any), ("seconds", 0), ("seconds", 11), ("version", 2),
            ("mediaType", "image/png"), ("digest", Data([0]).base64EncodedString()),
            ("key", Data([0]).base64EncodedString()), ("expiresAt", Int64.max), ("issuedAt", Int64.min)
        ] {
            var invalid = json
            invalid[field] = value
            let bytes = try JSONSerialization.data(withJSONObject: invalid)
            XCTAssertThrowsError(try JSONDecoder().decode(Snap.self, from: bytes), field)
        }
        for seconds in [nil, 1, 10] as [Int?] {
            for retention in Retention.allCases {
                let valid = try Snap(senderID: snap.senderID, recipientID: snap.recipientID,
                                     issuedAt: snap.issuedAt, digest: first.digest, key: first.key,
                                     seconds: seconds, retention: retention)
                XCTAssertEqual(try JSONDecoder().decode(Snap.self, from: JSONEncoder().encode(valid)), valid)
            }
        }
    }

    private func portraitJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1500, height: 2000))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 1500, y: 0, width: 1500, height: 2000))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Synthetic camera"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        // Embed an uncompressed 2 × 2 RGB thumbnail in the JFIF APP0 segment.
        // ImageIO can synthesize thumbnails on demand, so inspect the bytes.
        var jpeg = bytes as Data
        XCTAssertEqual(try jfifThumbnailSize(jpeg), [0, 0])
        XCTAssertEqual(jpeg[4], 0)
        XCTAssertEqual(jpeg[5], 16)
        jpeg[5] = 28
        jpeg[18] = 2
        jpeg[19] = 2
        jpeg.insert(contentsOf: Array(repeating: UInt8(127), count: 12), at: 20)
        return jpeg
    }

    private func jfifThumbnailSize(_ jpeg: Data) throws -> [UInt8] {
        let jfifHeader: [UInt8] = [0xff, 0xd8, 0xff, 0xe0]
        guard jpeg.count >= 20, jpeg.starts(with: jfifHeader),
              jpeg[6..<11].elementsEqual([0x4a, 0x46, 0x49, 0x46, 0x00]) else {
            throw NSError(domain: "Expected a JFIF JPEG header", code: 1)
        }
        return [jpeg[18], jpeg[19]]
    }

    private func pixel(_ image: CGImage, y: Int) throws -> [UInt8] {
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2, y: y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                  bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }

    private func seal(_ jpeg: Data) throws -> SealedPhoto {
        let key = SymmetricKey(size: .bits256)
        let combined = try XCTUnwrap(AES.GCM.seal(jpeg, using: key).combined)
        return SealedPhoto(ciphertext: combined, digest: Data(SHA256.hash(data: combined)),
                           key: key.withUnsafeBytes { Data($0) })
    }
}
