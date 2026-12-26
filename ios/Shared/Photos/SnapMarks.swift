import CoreGraphics
import Foundation

/// What was added to a photo or video. The text is on top.
struct SnapMarks: Equatable, Sendable {
    var drawing: SnapDrawing?
    var caption: SnapCaption?

    var isEmpty: Bool { drawing == nil && caption == nil }
}

/// Lines drawn on a photo or video. Every phone draws them from the same points, so they look alike.
struct SnapDrawing: Codable, Equatable, Sendable {
    struct Stroke: Equatable, Sendable {
        /// Red, green and blue in sRGB.
        var color: [UInt8]
        /// The height of the picture is 1, for the points too. They count from its top left.
        var width: Double
        var points: [CGPoint]
    }

    /// Beside the longest text and the most video parts, this still fits one message.
    static let maximumBytes = 24_576
    private static let version: UInt8 = 1
    private static let headerBytes = 7
    /// A little under one pixel of a phone. The others are for drawings that would be too long.
    private static let tolerances = [0.0004, 0.0008, 0.0016, 0.0032]
    // Lines can leave the picture and come back. A wide video has almost one and a half times its height
    // above and below it on a screen.
    private static let range = -2.0...3.0

    let data: Data

    /// What `data` was, on this phone. From anyone else it is decoded, which has a limit.
    init(kept data: Data) { self.data = data }

    /// Nil without strokes, or if they don't fit even with fewer points.
    init?(_ strokes: [Stroke], limit: Int? = maximumBytes) {
        guard !strokes.isEmpty else { return nil }
        for tolerance in Self.tolerances {
            let data = Self.encoded(strokes, tolerance: tolerance)
            if data.count <= limit ?? .max { self.data = data; return }
        }
        return nil
    }

    init(from decoder: any Decoder) throws {
        data = try decoder.singleValueContainer().decode(Data.self)
        guard data.count <= Self.maximumBytes else { throw VideoDescriptor.Failure.invalidDescriptor }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }

    private static func encoded(_ strokes: [Stroke], tolerance: Double) -> Data {
        var data = Data([version])
        func add(_ value: Double, in range: ClosedRange<Double>) {
            let part = (min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)
            let number = UInt16((part * Double(UInt16.max)).rounded())
            data.append(contentsOf: [UInt8(number >> 8), UInt8(number & 0xff)])
        }
        for stroke in strokes {
            let points = simplified(stroke.points, tolerance: tolerance).prefix(Int(UInt16.max))
            guard !points.isEmpty, stroke.color.count == 3 else { continue }
            data.append(contentsOf: stroke.color)
            add(stroke.width, in: 0...1)
            data.append(contentsOf: [UInt8(points.count >> 8), UInt8(points.count & 0xff)])
            for point in points {
                add(point.x, in: range)
                add(point.y, in: range)
            }
        }
        return data
    }

    /// Empty for a drawing this version can't read, which must not cost anyone the video.
    var strokes: [Stroke] {
        let bytes = [UInt8](data)
        guard bytes.first == Self.version else { return [] }
        var place = 1, strokes: [Stroke] = []
        func number(_ index: Int) -> Int { Int(bytes[index]) << 8 | Int(bytes[index + 1]) }
        func share(_ index: Int) -> Double { Double(number(index)) / Double(UInt16.max) }
        while place < bytes.count {
            guard place + Self.headerBytes <= bytes.count else { return [] }
            let count = number(place + 5), start = place + Self.headerBytes
            guard count > 0, start + 4 * count <= bytes.count else { return [] }
            let span = Self.range.upperBound - Self.range.lowerBound
            strokes.append(Stroke(color: Array(bytes[place..<place + 3]), width: share(place + 3), points: (0..<count).map {
                CGPoint(x: Self.range.lowerBound + share(start + 4 * $0) * span,
                        y: Self.range.lowerBound + share(start + 4 * $0 + 2) * span)
            }))
            place = start + 4 * count
        }
        return strokes
    }

    /// Leaves out every point that is closer than this to the line without it.
    static func simplified(_ points: [CGPoint], tolerance: Double) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var spans = [(0, points.count - 1)]
        while let (first, last) = spans.popLast() {
            guard last - first > 1 else { continue }
            let start = points[first], end = points[last]
            let along = CGPoint(x: end.x - start.x, y: end.y - start.y), length = along.x * along.x + along.y * along.y
            var farthest = 0.0, index = first
            for next in first + 1..<last {
                let away = CGPoint(x: points[next].x - start.x, y: points[next].y - start.y)
                let part = length > 0 ? min(1, max(0, (away.x * along.x + away.y * along.y) / length)) : 0
                let distance = hypot(away.x - part * along.x, away.y - part * along.y)
                if distance > farthest { farthest = distance; index = next }
            }
            guard farthest > tolerance else { continue }
            keep[index] = true
            spans.append((first, index))
            spans.append((index, last))
        }
        return zip(points, keep).filter(\.1).map(\.0)
    }

    /// Where the lines are on a picture of this size, to the edge of their ink.
    func area(on picture: CGSize) -> CGRect {
        strokes.reduce(CGRect.null) { area, stroke in
            let ink = stroke.width * picture.height / 2 + 1
            return stroke.points.reduce(area) { area, point in
                area.union(CGRect(x: point.x * picture.height, y: point.y * picture.height, width: 0, height: 0).insetBy(dx: -ink, dy: -ink))
            }
        }
    }

    /// The origin of the context is the top left of the picture.
    func draw(in context: CGContext, picture: CGSize) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in strokes {
            let parts = stroke.color.map { CGFloat($0) / 255 }
            context.setStrokeColor(CGColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: 1))
            context.setLineWidth(stroke.width * picture.height)
            let points = stroke.points.map { CGPoint(x: $0.x * picture.height, y: $0.y * picture.height) }
            context.move(to: points[0])
            for point in points.dropFirst() { context.addLine(to: point) }
            // A tap leaves a dot.
            if points.count == 1 { context.addLine(to: points[0]) }
            context.strokePath()
        }
    }
}

/// The text on a photo or video, and where its band is.
struct SnapCaption: Codable, Equatable, Sendable {
    static let maximumCharacters = 200
    /// 200 of the longest emoji fit. One character can also carry any number of accents.
    static let maximumBytes = 8_192

    let text: String
    /// The middle of the band, from 0 at the top of the picture to 1 at the bottom.
    let y: Double

    init?(text: String, y: Double) {
        guard Self.fits(text), text.unicodeScalars.contains(where: Self.shows) else { return nil }
        self.init(bounded: text, y: y)
    }

    /// Only limits that every version of iOS agrees on. What counts as one character, or as invisible,
    /// can change, and must not cost someone a video or their saved chats.
    private init?(bounded text: String, y: Double) {
        let text = Self.flat(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= Self.maximumBytes, y.isFinite, (0...1).contains(y) else { return nil }
        self.text = text
        self.y = y
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let caption = Self(bounded: try values.decode(String.self, forKey: .text),
                                 y: try values.decode(Double.self, forKey: .y))
        else { throw VideoDescriptor.Failure.invalidDescriptor }
        self = caption
    }

    private static func shows(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        return !properties.isWhitespace && !properties.isDefaultIgnorableCodePoint &&
            ![.control, .format].contains(properties.generalCategory) && scalar != "\u{2800}" // An empty Braille cell.
    }

    private static func flat(_ text: String) -> String { String(text.map { $0.isNewline ? " " : $0 }) }

    private static func fits(_ text: String) -> Bool {
        text.utf8.count <= maximumBytes && text.count <= maximumCharacters
    }

    /// As much of `insert` as there is room for, on one line. The rest of the text stays.
    static func fitting(_ insert: String, into text: String, replacing range: NSRange) -> String {
        var insert = flat(String(insert.prefix(maximumCharacters)))
        while !insert.isEmpty, !fits((text as NSString).replacingCharacters(in: range, with: insert)) { insert.removeLast() }
        return insert
    }
}
