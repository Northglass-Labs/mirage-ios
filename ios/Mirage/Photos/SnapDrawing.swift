import PencilKit
import SwiftUI

/// The text takes UIKit's fonts, so this stays with the screens.
extension SnapMarks {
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

extension DrawingDraft {
    /// Goes on from what was drawn before.
    init(_ drawing: SnapDrawing?, ink: PKDrawing) {
        self.init()
        self.drawing = drawing
        self.ink = ink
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
