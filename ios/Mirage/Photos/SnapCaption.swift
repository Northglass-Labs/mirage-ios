import CoreText
import SwiftUI
import UIKit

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

/// The text of the snap in review, as typed so far.
struct CaptionDraft: Equatable {
    private(set) var text = ""
    private(set) var y = 0.5
    private(set) var typing = false
    var caption: SnapCaption? { SnapCaption(text: text, y: y) }

    mutating func start() { typing = true }

    mutating func type(_ text: String) {
        self.text = SnapCaption.fitting(text, into: "", replacing: NSRange())
    }

    mutating func finish() {
        guard let caption else { self = CaptionDraft(); return }
        text = caption.text
        typing = false
    }

    mutating func move(by distance: CGFloat, in picture: CGSize) {
        guard let caption, picture.height > 0 else { return }
        let place = CaptionLayout(caption, picture: picture).band.midY + distance
        guard let moved = SnapCaption(text: text, y: min(max(0, place / picture.height), 1)) else { return }
        y = CaptionLayout(moved, picture: picture).band.midY / picture.height
    }
}

/// Places the text the same way on every screen and in a full-size photo.
struct CaptionLayout {
    /// Letter spacing changes with the font size, so lines always break at this size and are then scaled.
    static let referenceSize: CGFloat = 20
    private static let padding: CGFloat = 6

    let band: CGRect
    let fontSize: CGFloat
    let lines: [CTLine]
    private let baselines: [CGPoint]

    /// Regular even with Bold Text on, so that lines break alike on every phone.
    static func font(ofSize size: CGFloat) -> UIFont {
        let weight = [0x77676874: 400] // The "wght" axis. Bold Text changes every other way to ask for regular.
        let regular = CTFontDescriptorCreateWithAttributes([kCTFontVariationAttribute: weight] as CFDictionary)
        return CTFontCreateCopyWithAttributes(UIFont.systemFont(ofSize: size) as CTFont, size, nil, regular) as UIFont
    }

    static func metrics(for picture: CGSize) -> (fontSize: CGFloat, wrap: CGFloat) {
        picture.height > picture.width ? (picture.height * 0.023, picture.height * 0.33)
            : (picture.height * 0.045, picture.width * 0.7)
    }

    init(_ caption: SnapCaption, picture: CGSize) {
        let metrics = Self.metrics(for: picture)
        let font = Self.font(ofSize: Self.referenceSize)
        let text = NSAttributedString(string: caption.text, attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let lines = Self.lines(text, width: metrics.wrap * Self.referenceSize / metrics.fontSize)
        var bottom = Self.padding
        var places: [CGPoint] = []
        for line in lines {
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            // Some scripts are taller than the system font.
            places.append(CGPoint(x: -width / 2, y: bottom + max(ascent, font.ascender)))
            bottom += max(ascent, font.ascender) + max(descent, -font.descender)
        }
        let height = bottom + Self.padding
        // Only characters as wide as a line can need more room than the picture has.
        let scale = min(metrics.fontSize / Self.referenceSize, picture.height / height)
        let top = CaptionPlacement.top(center: caption.y * picture.height, height: height * scale, bottom: picture.height)
        band = CGRect(x: 0, y: top, width: picture.width, height: height * scale)
        fontSize = Self.referenceSize * scale
        self.lines = lines
        baselines = places
    }

    private static func lines(_ text: NSAttributedString, width: Double) -> [CTLine] {
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let characters = text.string as NSString
        var lines: [CTLine] = [], start = 0
        while start < characters.length {
            let next = start + max(1, CTTypesetterSuggestLineBreak(typesetter, start, width))
            var end = next
            while end > start, characters.character(at: end - 1) == 0x20 { end -= 1 }
            if end > start { lines.append(CTTypesetterCreateLine(typesetter, CFRange(location: start, length: end - start))) }
            start = next
        }
        return lines
    }

    /// The origin of the context is the top left of the picture.
    func draw(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(gray: 0, alpha: 0.6)
        context.fill(band)
        context.translateBy(x: band.midX, y: band.minY)
        let scale = fontSize / Self.referenceSize
        context.scaleBy(x: scale, y: scale)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for (line, place) in zip(lines, baselines) {
            context.textPosition = place
            CTLineDraw(line, context)
        }
    }
}

struct CaptionOverlay: View {
    let caption: SnapCaption
    let picture: CGRect
    /// What VoiceOver calls it.
    let label: String

    var body: some View {
        if picture.height > 0 {
            let layout = CaptionLayout(caption, picture: picture.size)
            Canvas { context, _ in
                context.withCGContext { context in
                    context.translateBy(x: 0, y: -layout.band.minY)
                    layout.draw(in: context)
                }
            }
            .frame(width: layout.band.width, height: layout.band.height)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(caption.text)
            .position(x: picture.midX, y: picture.minY + layout.band.midY)
            .allowsHitTesting(false)
        }
    }
}

/// Keeps the band at its place, or just above the keyboard if that would cover it.
struct CaptionPlacement: Layout {
    let center: CGFloat

    static func top(center: CGFloat, height: CGFloat, bottom: CGFloat) -> CGFloat {
        max(0, min(center - height / 2, bottom - height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews {
            let size = ProposedViewSize(width: bounds.width, height: nil)
            let top = Self.top(center: center, height: view.sizeThatFits(size).height, bottom: bounds.height)
            view.place(at: CGPoint(x: bounds.minX, y: bounds.minY + top), proposal: size)
        }
    }
}

/// The band while its text is typed.
struct CaptionEditor: View {
    @Binding var draft: CaptionDraft
    /// Where the picture is on the whole screen.
    let picture: CGRect
    let label: String

    var body: some View {
        let metrics = CaptionLayout.metrics(for: picture.size)
        ZStack {
            Color.clear.contentShape(Rectangle())
                .onTapGesture { draft.finish() }
                .accessibilityElement()
                .accessibilityLabel("Done")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { draft.finish() }
                .ignoresSafeArea()
            CaptionPlacement(center: picture.minY + draft.y * picture.height) {
                CaptionField(draft: $draft, fontSize: metrics.fontSize, label: label)
                    .frame(width: metrics.wrap)
                    .padding(.vertical, 6 * metrics.fontSize / CaptionLayout.referenceSize)
                    .frame(maxWidth: .infinity)
                    .background(.black.opacity(0.6))
            }
            .ignoresSafeArea(.container)
        }
        .accessibilityAction(.escape) { draft.finish() }
    }
}

struct CaptionField: UIViewRepresentable {
    @Binding var draft: CaptionDraft
    let fontSize: CGFloat
    let label: String

    final class Field: UITextView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { becomeFirstResponder() }
        }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var draft: Binding<CaptionDraft>
        init(_ draft: Binding<CaptionDraft>) { self.draft = draft }

        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if text == "\n" {
                draft.wrappedValue.finish()
                return false
            }
            // Leave a word alone while its keyboard is still composing it.
            guard view.markedTextRange == nil else { return true }
            let fitting = SnapCaption.fitting(text, into: view.text, replacing: range)
            guard fitting != text else { return true }
            if let start = view.position(from: view.beginningOfDocument, offset: range.location),
               let end = view.position(from: start, offset: range.length),
               let place = view.textRange(from: start, to: end) { view.replace(place, withText: fitting) }
            return false
        }

        func textViewDidChange(_ view: UITextView) { draft.wrappedValue.type(view.text) }
    }

    func makeCoordinator() -> Coordinator { Coordinator($draft) }

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.delegate = context.coordinator
        field.text = draft.text
        field.font = CaptionLayout.font(ofSize: fontSize)
        field.textColor = .white
        field.textAlignment = .center
        field.backgroundColor = .clear
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.isScrollEnabled = false
        field.returnKeyType = .done
        field.keyboardAppearance = .dark
        field.supportsAdaptiveImageGlyph = false
        field.accessibilityLabel = label
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.draft = $draft
        if field.markedTextRange == nil, field.text != draft.text { field.text = draft.text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: uiView.sizeThatFits(CGSize(width: width, height: .infinity)).height)
    }
}

/// What is in front of the picture in review.
struct ControlAreas: PreferenceKey {
    struct Area {
        let bounds: Anchor<CGRect>
        /// A notice only shows something, so a drag that starts on it can still move the text.
        let isNotice: Bool
        /// The scroll view it is in. The rest of it is out of view.
        var clip: Anchor<CGRect>?

        /// Nil if none of it can be seen.
        func visible(in geometry: GeometryProxy) -> CGRect? {
            let frame = geometry[bounds], seen = clip.map { frame.intersection(geometry[$0]) } ?? frame
            return seen.isEmpty ? nil : seen
        }
    }
    static var defaultValue: [Area] { [] }
    static func reduce(value: inout [Area], nextValue: () -> [Area]) { value += nextValue() }
}

extension View {
    func coversPicture(isNotice: Bool = false) -> some View {
        transformAnchorPreference(key: ControlAreas.self, value: .bounds) { $0.append(.init(bounds: $1, isNotice: isNotice)) }
    }

    /// For a scroll view with controls in it.
    func clipsControls() -> some View {
        transformAnchorPreference(key: ControlAreas.self, value: .bounds) { areas, bounds in
            for index in areas.indices { areas[index].clip = bounds }
        }
    }
}

/// Covers the picture in review. A tap types. A drag up or down moves the text from anywhere,
/// because a control can cover the text itself.
struct CaptionSurface: UIViewRepresentable {
    let hasText: Bool
    /// UIKit would offer their touches to this view too.
    let controls: [CGRect]
    let notices: [CGRect]
    let tap: () -> Void
    let move: (CGFloat) -> Void

    final class Surface: UIView {
        var hasText = false
        var controls: [CGRect] = []
        var notices: [CGRect] = []
        var tap: (() -> Void)?
        var move: ((CGFloat) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
            let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
            drag.maximumNumberOfTouches = 1
            addGestureRecognizer(drag)
            accessibilityLabel = "Add text"
            accessibilityTraits = .button
        }

        required init?(coder: NSCoder) { nil }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            super.point(inside: point, with: event) && !controls.contains { $0.contains(point) }
        }

        func types(at point: CGPoint) -> Bool { !notices.contains { $0.contains(point) } }

        func moves(_ travel: CGPoint) -> Bool { hasText && abs(travel.y) > abs(travel.x) }

        @objc private func tapped() { tap?() }

        @objc private func dragged(_ drag: UIPanGestureRecognizer) {
            move?(drag.translation(in: self).y)
            drag.setTranslation(.zero, in: self)
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            if let drag = recognizer as? UIPanGestureRecognizer { return moves(drag.translation(in: self)) }
            return types(at: recognizer.location(in: self))
        }

        override func accessibilityActivate() -> Bool {
            tap?()
            return true
        }
    }

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        view.hasText = hasText
        view.controls = controls
        view.notices = notices
        view.tap = tap
        view.move = move
        view.isUserInteractionEnabled = context.environment.isEnabled
        // Once there is text, VoiceOver edits it there.
        view.isAccessibilityElement = !hasText
    }
}
