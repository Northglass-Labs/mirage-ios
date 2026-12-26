import CoreGraphics
import Foundation

/// Pictures with a drawing and text in them.
extension PhotoCodec {
    /// The small picture of a story, with what was added to it.
    static func preview(of image: CGImage, marks: SnapMarks? = nil) throws -> Data {
        let scale = min(1, Double(previewEdge) / Double(max(image.width, image.height)))
        return try fitted(flattened(image, scale: scale, marks: marks?.draw), qualities: [0.6, 0.45, 0.3],
                          limit: StoryContent.maximumPreviewBytes)
    }

    /// The same photo with a drawing and text in it, under a new key.
    static func adding(_ marks: SnapMarks, to photo: SealedPhoto) throws -> SealedPhoto {
        try seal(flattened(render(photo), scale: 1, marks: marks.draw))
    }
}
