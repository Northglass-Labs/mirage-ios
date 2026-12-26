import SwiftUI

/// A downward drag on something open. It only decides; the views move.
struct DragToClose: Equatable {
    static let closingDistance: CGFloat = 120
    /// Where the drag would end by itself.
    static let closingReach: CGFloat = 400
    /// A finger that goes no farther can still be a tap.
    static let slack: CGFloat = 12

    /// It begins once it is clearly downward: more than 12 points down and twice as far down as sideways.
    static func begins(_ translation: CGSize) -> Bool {
        translation.height > slack && translation.height >= 2 * abs(translation.width)
    }

    static func closes(translation: CGSize, predictedEnd: CGSize) -> Bool {
        translation.height > closingDistance || predictedEnd.height > closingReach
    }

    /// Where the finger has it. It sets off from its place, however far the finger was when the drag began.
    static func offset(_ translation: CGSize, begunAt start: CGSize) -> CGSize {
        CGSize(width: translation.width - start.width, height: translation.height - start.height)
    }

    /// 1 at rest, 0.85 at 400 points.
    static func scale(_ translation: CGSize) -> CGFloat { 1 - 0.15 * part(translation) }

    /// 1 at rest, 0.4 at 400 points.
    static func backdrop(_ translation: CGSize) -> Double { 1 - 0.6 * part(translation) }

    /// Something in the middle of the screen, where the finger has it.
    static func frame(_ place: CGRect, draggedBy offset: CGSize) -> CGRect {
        let shrunk = 1 - scale(offset)
        return place.insetBy(dx: place.width * shrunk / 2, dy: place.height * shrunk / 2).offsetBy(dx: offset.width, dy: offset.height)
    }

    private static func part(_ translation: CGSize) -> CGFloat { min(1, max(0, translation.height / 400)) }
}

extension View {
    /// A drag downward closes what is open. `offset` is where the finger has it meanwhile, for the views that
    /// move; it stays zero if nothing `follows`, and springs back if the drag closes nothing.
    func dragsToClose(follows: Bool, offset: Binding<CGSize> = .constant(.zero), onClose: @escaping () -> Void) -> some View {
        modifier(DragsToClose(follows: follows, offset: offset, onClose: onClose))
    }

    /// Where a finger has it.
    func dragged(by offset: CGSize) -> some View { scaleEffect(DragToClose.scale(offset)).offset(offset) }
}

private struct DragsToClose: ViewModifier {
    let follows: Bool
    @Binding var offset: CGSize
    let onClose: () -> Void
    /// How far the finger was when the drag began.
    @State private var start: CGSize?
    @GestureState private var isDown = false

    func body(content: Content) -> some View {
        content
            // Before any tap below. SwiftUI lets a tap go some way, so a short drag could be both,
            // and that tap would open the next snap.
            .highPriorityGesture(DragGesture(minimumDistance: DragToClose.slack, coordinateSpace: .global)
                .updating($isDown) { _, isDown, _ in isDown = true }
                .onChanged { drag in
                    if start == nil, DragToClose.begins(drag.translation) { start = drag.translation }
                    if let start, follows { offset = DragToClose.offset(drag.translation, begunAt: start) }
                }
                .onEnded { drag in
                    if start != nil, DragToClose.closes(translation: drag.translation, predictedEnd: drag.predictedEndTranslation) { onClose() }
                })
            // Also when iOS takes the touch away, which doesn't end the drag.
            .onChange(of: isDown) {
                guard !isDown else { return }
                start = nil
                if offset != .zero { withAnimation(.spring(duration: 0.3, bounce: 0.2)) { offset = .zero } }
            }
    }
}
