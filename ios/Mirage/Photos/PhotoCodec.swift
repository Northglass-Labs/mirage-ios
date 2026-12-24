import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct SealedPhoto: Sendable, Equatable {
    let ciphertext: Data
    let digest: Data
    let key: Data
}

enum PhotoCodec {
    static let maximumEdge = 2048
    private static let maximumCaptureBytes = 32 * 1024 * 1024
    static let maximumJPEGBytes = 5 * 1024 * 1024
    // AES.GCM's combined representation includes a 12-byte nonce and 16-byte tag.
    static let maximumCiphertextBytes = maximumJPEGBytes + 28

    enum Failure: Error {
        case invalidSize
        case invalidImage
        case invalidDigest
        case invalidKey
        case encodingFailed
    }

    static func prepare(_ source: Data, framing: CGSize? = nil) throws -> SealedPhoto {
        let image = try jpegSource(source, limit: maximumCaptureBytes)
        _ = try dimensions(of: image)
        return try seal(framed(downsample(image, edge: maximumEdge), to: framing))
    }

    /// Seals an upright image as a clean sRGB JPEG. One too large for a message loses quality first,
    /// then size, so it is never refused for that.
    static func seal(_ image: CGImage, limit: Int = maximumJPEGBytes) throws -> SealedPhoto {
        let jpeg = try fitted(flattened(image, scale: 1), qualities: [0.85, 0.7, 0.55, 0.4], limit: limit)
        let key = SymmetricKey(size: .bits256)
        guard let ciphertext = try AES.GCM.seal(jpeg, using: key).combined else {
            throw Failure.encodingFailed
        }
        return SealedPhoto(ciphertext: ciphertext, digest: Data(SHA256.hash(data: ciphertext)),
                           key: key.withUnsafeBytes { Data($0) })
    }

    private static func fitted(_ pixels: CGImage, qualities: [Double], limit: Int) throws -> Data {
        var pixels = pixels, jpeg = Data()
        for quality in qualities {
            jpeg = try encoded(pixels, quality: quality)
            if jpeg.count <= limit { return jpeg }
        }
        while jpeg.count > limit {
            guard max(pixels.width, pixels.height) > 1 else { throw Failure.invalidSize }
            pixels = try flattened(pixels, scale: 0.75)
            jpeg = try encoded(pixels, quality: qualities.last ?? 0.4)
        }
        return jpeg
    }

    static let previewEdge = 640

    /// The small picture of a story, with what was added to it.
    static func preview(of image: CGImage, marks: SnapMarks? = nil) throws -> Data {
        let scale = min(1, Double(previewEdge) / Double(max(image.width, image.height)))
        return try fitted(flattened(image, scale: scale, marks: marks), qualities: [0.6, 0.45, 0.3],
                          limit: StoryContent.maximumPreviewBytes)
    }

    static func preview(from jpeg: Data) throws -> CGImage {
        let source = try jpegSource(jpeg, limit: StoryContent.maximumPreviewBytes), (width, height) = try dimensions(of: source)
        guard width <= previewEdge, height <= previewEdge else { throw Failure.invalidSize }
        return try downsample(source, edge: previewEdge)
    }

    /// A photo that came in parts, or its small copy.
    static func picture(from jpeg: Data, edge: Int = maximumEdge) throws -> CGImage {
        let source = try jpegSource(jpeg, limit: maximumJPEGBytes), (width, height) = try dimensions(of: source)
        guard width <= maximumEdge, height <= maximumEdge else { throw Failure.invalidSize }
        return try downsample(source, edge: edge)
    }

    /// The same photo with a drawing and text in it, under a new key.
    static func adding(_ marks: SnapMarks, to photo: SealedPhoto) throws -> SealedPhoto {
        try seal(flattened(render(photo), scale: 1, marks: marks))
    }

    /// sRGB pixels with transparency on white.
    private static func flattened(_ image: CGImage, scale: Double, marks: SnapMarks? = nil) throws -> CGImage {
        let bounds = CGRect(x: 0, y: 0, width: max(1, (Double(image.width) * scale).rounded()),
                            height: max(1, (Double(image.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(bounds.width), height: Int(bounds.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw Failure.encodingFailed
        }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        if let marks {
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            marks.draw(in: context, picture: bounds.size)
        }
        guard let pixels = context.makeImage() else { throw Failure.encodingFailed }
        return pixels
    }

    private static func encoded(_ pixels: CGImage, quality: Double) throws -> Data {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.encodingFailed
        }
        // Only the upright pixels enter the destination; no source metadata is copied.
        CGImageDestinationAddImage(destination, pixels, [
            kCGImageDestinationLossyCompressionQuality: quality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.encodingFailed }
        return try withoutMetadata(bytes as Data)
    }

    static func verifyDigest(_ ciphertext: Data, expected digest: Data) throws {
        guard ciphertext.count > 28, ciphertext.count <= maximumCiphertextBytes else {
            throw Failure.invalidSize
        }
        guard digest == Data(SHA256.hash(data: ciphertext)) else {
            throw Failure.invalidDigest
        }
    }

    static func render(_ photo: SealedPhoto) throws -> CGImage {
        let source = try authenticatedSource(photo)
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { throw Failure.invalidImage }
        return image
    }

    nonisolated static func preview(_ photo: SealedPhoto) async throws -> CGImage {
        try Task.checkCancellation()
        return try thumbnail(photo, edge: 768)
    }

    static func thumbnail(_ photo: SealedPhoto, edge: Int) throws -> CGImage {
        try downsample(authenticatedSource(photo), edge: edge)
    }

    // Crop before encoding so pixels outside the edge-to-edge review never leave this phone.
    private static func framed(_ image: CGImage, to size: CGSize?) throws -> CGImage {
        guard let size else { return image }
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw Failure.invalidSize
        }
        let scale = min(CGFloat(image.width) / size.width, CGFloat(image.height) / size.height)
        let width = (size.width * scale).rounded(.down)
        let height = (size.height * scale).rounded(.down)
        let rect = CGRect(x: ((CGFloat(image.width) - width) / 2).rounded(.down),
                          y: ((CGFloat(image.height) - height) / 2).rounded(.down),
                          width: width, height: height)
        guard scale.isFinite, width >= 1, height >= 1, let crop = image.cropping(to: rect) else {
            throw Failure.invalidSize
        }
        return crop
    }

    // ImageIO downsamples without first creating a full-sized CGImage.
    static func downsample(_ source: CGImageSource, edge: Int, index: Int = 0) throws -> CGImage {
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary), image.width <= edge, image.height <= edge else { throw Failure.invalidImage }
        return image
    }

    /// The same picture for the camera roll. Another app could have sent details with it.
    static func copy(_ photo: SealedPhoto) throws -> Data {
        _ = try authenticatedSource(photo)
        return try withoutMetadata(clear(photo))
    }

    private static func clear(_ photo: SealedPhoto) throws -> Data {
        guard photo.key.count == 32 else { throw Failure.invalidKey }
        try verifyDigest(photo.ciphertext, expected: photo.digest)
        let sealed = try AES.GCM.SealedBox(combined: photo.ciphertext)
        return try AES.GCM.open(sealed, using: SymmetricKey(data: photo.key))
    }

    private static func authenticatedSource(_ photo: SealedPhoto) throws -> CGImageSource {
        let jpeg = try clear(photo)
        let source = try jpegSource(jpeg, limit: maximumJPEGBytes)
        let (width, height) = try dimensions(of: source)
        guard width <= maximumEdge, height <= maximumEdge else { throw Failure.invalidSize }
        return source
    }

    // ImageIO creates an EXIF dictionary even for a fresh raster. Remove EXIF and XMP,
    // IPTC and comment segments from the JPEG headers.
    private static func withoutMetadata(_ jpeg: Data) throws -> Data {
        guard jpeg.starts(with: [0xff, 0xd8]) else { throw Failure.encodingFailed }
        var clean = jpeg
        var offset = 2
        while offset + 4 <= clean.count {
            guard clean[offset] == 0xff else { throw Failure.encodingFailed }
            let marker = clean[offset + 1]
            // The scan contains compressed pixels; header segments end here.
            if marker == 0xda { return clean }
            let length = Int(clean[offset + 2]) * 256 + Int(clean[offset + 3])
            let end = offset + 2 + length
            guard length >= 2, end <= clean.count else { throw Failure.encodingFailed }
            if [0xe1, 0xed, 0xfe].contains(marker) {
                clean.removeSubrange(offset..<end)
            } else {
                offset = end
            }
        }
        throw Failure.encodingFailed
    }

    private static func jpegSource(_ bytes: Data, limit: Int) throws -> CGImageSource {
        guard !bytes.isEmpty, bytes.count <= limit else { throw Failure.invalidSize }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1 else {
            throw Failure.invalidImage
        }
        return source
    }

    private static func dimensions(of source: CGImageSource) throws -> (Int, Int) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0 else {
            throw Failure.invalidImage
        }
        return (width, height)
    }
}
