import PencilKit
import SwiftUI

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

    private let data: Data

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

/// What was added to a photo or video. The text is on top.
struct SnapMarks: Equatable, Sendable {
    var drawing: SnapDrawing?
    var caption: SnapCaption?

    var isEmpty: Bool { drawing == nil && caption == nil }

    func area(on picture: CGSize) -> CGRect {
        var area = drawing?.area(on: picture) ?? .null
        if let caption { area = area.union(CaptionLayout(caption, picture: picture).band) }
        return area.intersection(CGRect(origin: .zero, size: picture))
    }

    /// The origin of the context is the top left of the picture.
    func draw(in context: CGContext, picture: CGSize) {
        drawing?.draw(in: context, picture: picture)
        if let caption { CaptionLayout(caption, picture: picture).draw(in: context) }
    }
}

struct DrawingOverlay: View {
    let drawing: SnapDrawing
    let picture: CGRect

    var body: some View {
        Canvas { context, _ in
            context.withCGContext { drawing.draw(in: $0, picture: picture.size) }
        }
        .frame(width: picture.width, height: picture.height)
        .position(x: picture.midX, y: picture.midY)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Drawing")
    }
}

/// The drawing on the snap in review.
struct DrawingDraft {
    static let colors: [(name: String, value: UIColor)] = [
        ("White", .white), ("Black", .black), ("Red", color(255, 59, 48)), ("Orange", color(255, 149, 0)),
        ("Yellow", color(255, 214, 10)), ("Green", color(52, 199, 89)), ("Blue", color(10, 132, 255)), ("Purple", color(191, 90, 242))
    ]
    private static func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> UIColor {
        UIColor(red: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    }

    private(set) var ink = PKDrawing()
    private(set) var drawing: SnapDrawing?
    private(set) var active = false
    /// The last line didn't fit.
    private(set) var full = false
    /// Counts what changed the ink other than drawing. PencilKit can't tell whether two drawings are alike.
    private(set) var corrections = 0
    var color = 2

    mutating func start() { active = true }

    mutating func finish() {
        active = false
        full = false
    }

    /// False, and nothing changes, if the drawing would be too long.
    @discardableResult
    mutating func draw(_ ink: PKDrawing, on picture: CGRect, limit: Int?) -> Bool {
        let strokes = ink.strokes.compactMap { Self.stroke($0, on: picture) }
        let drawing = SnapDrawing(strokes, limit: limit)
        full = drawing == nil && !strokes.isEmpty
        guard !full else { corrections += 1; return false }
        self.ink = ink
        self.drawing = drawing
        return true
    }

    mutating func undo(on picture: CGRect, limit: Int?) {
        draw(PKDrawing(strokes: ink.strokes.dropLast()), on: picture, limit: limit)
        corrections += 1
    }

    /// PencilKit draws a line thicker or thinner than its size says. This is how thick.
    static func thickness(of size: CGSize) -> CGFloat {
        let points = [0, 20, 40].map {
            PKStrokePoint(location: CGPoint(x: $0, y: 0), timeOffset: 0, size: size, opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let line = PKStroke(ink: PKInk(.monoline, color: .black), path: PKStrokePath(controlPoints: points, creationDate: .now))
        // One point stays free on each side.
        return max(1, line.renderBounds.height - 2)
    }

    private static func stroke(_ stroke: PKStroke, on picture: CGRect) -> SnapDrawing.Stroke? {
        guard picture.height > 0, let first = stroke.path.first else { return nil }
        var points = stroke.path.interpolatedPoints(by: .distance(1.5)).map(\.location)
        if points.isEmpty { points = [first.location] }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        stroke.ink.color.getRed(&red, green: &green, blue: &blue, alpha: nil)
        return SnapDrawing.Stroke(color: [red, green, blue].map { UInt8((min(max($0, 0), 1) * 255).rounded()) },
                                  width: thickness(of: first.size) / picture.height, points: points.map {
            let place = $0.applying(stroke.transform)
            return CGPoint(x: (place.x - picture.minX) / picture.height, y: (place.y - picture.minY) / picture.height)
        })
    }
}

/// Takes the lines from a finger or an Apple Pencil.
struct DrawingCanvas: UIViewRepresentable {
    static let inkWidth: CGFloat = 6 // Eight points on the screen.

    @Binding var draft: DrawingDraft
    /// Where the picture is in the canvas.
    let picture: CGRect
    let limit: Int?

    final class Canvas: PKCanvasView {
        private var paused: [UIGestureRecognizer] = []

        // The undo button takes back whole lines. Shaking or three fingers would leave the draft behind.
        override var undoManager: UndoManager? { nil }

        /// A line across the screen must not go back to the chat.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            for swipe in paused { swipe.isEnabled = true }
            paused = []
            guard window != nil, let navigation = sequence(first: self as UIResponder, next: \.next)
                .compactMap({ ($0 as? UIViewController)?.navigationController }).first else { return }
            var swipes = [navigation.interactivePopGestureRecognizer]
            if #available(iOS 26, *) { swipes.append(navigation.interactiveContentPopGestureRecognizer) }
            paused = swipes.compactMap(\.self).filter(\.isEnabled)
            for swipe in paused { swipe.isEnabled = false }
        }
    }

    @MainActor final class Coordinator: NSObject, PKCanvasViewDelegate {
        var canvas: DrawingCanvas
        private var corrections: Int
        private var correcting = false

        init(_ canvas: DrawingCanvas) {
            self.canvas = canvas
            corrections = canvas.draft.corrections
        }

        func correct(_ view: PKCanvasView) {
            guard corrections != canvas.draft.corrections else { return }
            corrections = canvas.draft.corrections
            correcting = true
            view.drawing = canvas.draft.ink
            correcting = false
        }

        func canvasViewDrawingDidChange(_ view: PKCanvasView) {
            guard !correcting else { return }
            canvas.draft.draw(view.drawing, on: canvas.picture, limit: canvas.limit)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas()
        view.drawingPolicy = .anyInput
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isScrollEnabled = false
        view.contentInsetAdjustmentBehavior = .never
        // In dark mode PencilKit would turn the colors over.
        view.overrideUserInterfaceStyle = .light
        view.drawing = draft.ink
        view.delegate = context.coordinator
        view.accessibilityLabel = "Drawing area"
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        context.coordinator.canvas = self
        let color = DrawingDraft.colors[draft.color].value
        if (view.tool as? PKInkingTool)?.color != color { view.tool = PKInkingTool(.monoline, color: color, width: Self.inkWidth) }
        context.coordinator.correct(view)
    }
}

/// The picture in review while someone draws on it.
struct DrawingEditor: View {
    @Binding var draft: DrawingDraft
    let picture: CGRect
    let limit: Int?
    let caption: SnapCaption?

    var body: some View {
        ZStack {
            ZStack {
                DrawingCanvas(draft: $draft, picture: picture, limit: limit)
                if let caption { CaptionOverlay(caption: caption, picture: picture, label: "Text") }
            }
            .ignoresSafeArea()
            VStack(spacing: 12) {
                HStack {
                    Button("Undo", systemImage: "arrow.uturn.backward") { draft.undo(on: picture, limit: limit) }
                        .labelStyle(.iconOnly).buttonStyle(CircleControl())
                        .disabled(draft.ink.strokes.isEmpty).opacity(draft.ink.strokes.isEmpty ? 0.5 : 1)
                    Spacer()
                    Button("Done") { draft.finish() }
                        .font(.headline).foregroundStyle(.white)
                        .padding(.horizontal, 20).frame(minHeight: 52)
                        .pictureGlass(in: Capsule())
                }
                Spacer()
                if draft.full {
                    Text("That line didn’t fit. Undo something to draw more.")
                        .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 18))
                        .allowsHitTesting(false)
                }
                palette
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .accessibilityAction(.escape) { draft.finish() }
    }

    private var palette: some View {
        HStack(spacing: 0) {
            ForEach(DrawingDraft.colors.indices, id: \.self) { index in
                let color = DrawingDraft.colors[index], chosen = draft.color == index
                Button { draft.color = index } label: {
                    Circle().fill(Color(color.value))
                        .overlay(Circle().strokeBorder(.white, lineWidth: chosen ? 3 : 1))
                        .frame(width: chosen ? 34 : 26, height: chosen ? 34 : 26)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(color.name)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .background(.black.opacity(0.64), in: Capsule())
        .animation(.snappy(duration: 0.2), value: draft.color)
        .sensoryFeedback(.selection, trigger: draft.color)
    }
}
