import SwiftUI
import UIKit

/// Right to reply, left on your own for its details. Letting go too soon does nothing.
struct MessageDrag: Equatable {
    enum Action { case reply, details }

    static let threshold: CGFloat = 58
    private static let limit: CGFloat = 84
    /// Where the system's own way back begins.
    static let edge: CGFloat = 28
    let replies: Bool
    let details: Bool

    func action(for travel: CGFloat) -> Action? {
        if travel >= Self.threshold, replies { return .reply }
        if travel <= -Self.threshold, details { return .details }
        return nil
    }

    /// How far the row follows the finger. It slows down after the point where letting go acts.
    func offset(for travel: CGFloat) -> CGFloat {
        guard travel > 0 ? replies : details else { return 0 }
        let distance = abs(travel), limit = Self.limit, threshold = Self.threshold
        let shown = distance <= threshold ? distance
            : threshold + (limit - threshold) * (1 - exp(-(distance - threshold) / (limit - threshold)))
        return travel < 0 ? -shown : shown
    }

    /// Clearly sideways, in a direction that does something, and not from the screen's edge.
    func begins(velocity: CGPoint, x: CGFloat) -> Bool {
        guard abs(velocity.x) > abs(velocity.y) * 1.5, x >= Self.edge else { return false }
        return velocity.x > 0 ? replies : details
    }
}

/// UIKit's recognizer can leave vertical movement to the list. A SwiftUI drag would hold up scrolling.
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    let drag: MessageDrag
    let enabled: () -> Bool
    let changed: (CGFloat) -> Void
    let ended: (CGFloat?) -> Void

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var owner: SidewaysPan
        init(_ owner: SidewaysPan) { self.owner = owner }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer, owner.enabled() else { return false }
            let start = pan.location(in: nil).x - pan.translation(in: nil).x
            return owner.drag.begins(velocity: pan.velocity(in: nil), x: start)
        }

        /// Since iOS 26 a drag anywhere can go back. Over a message, this one comes first.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && !(other is UIScreenEdgePanGestureRecognizer)
                && !(other.view is UIScrollView)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(self) }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.owner = self
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let travel = recognizer.translation(in: recognizer.view?.window).x
        switch recognizer.state {
        case .began, .changed: changed(travel)
        case .ended: ended(travel)
        case .cancelled, .failed: ended(nil)
        default: break
        }
    }
}

struct MessageDragModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var still
    let drag: MessageDrag
    let enabled: () -> Bool
    let act: (MessageDrag.Action) -> Void
    @State private var travel: CGFloat = 0

    func body(content: Content) -> some View {
        let offset = drag.offset(for: travel), action = drag.action(for: travel)
        content
            .offset(x: offset)
            .background(alignment: offset < 0 ? .trailing : .leading) {
                if offset != 0 {
                    Image(systemName: offset < 0 ? "info.circle.fill" : "arrowshape.turn.up.left.fill")
                        .font(.title3).foregroundStyle(action == nil ? Color.muted : Color.glow)
                        .scaleEffect(action == nil ? 0.6 + 0.3 * abs(offset) / MessageDrag.threshold : 1.1)
                        .opacity(min(1, abs(offset) / MessageDrag.threshold))
                        .padding(.horizontal, 10)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .gesture(SidewaysPan(drag: drag, enabled: enabled) { travel = $0 } ended: { last in
                if let last, let action = drag.action(for: last) { act(action) }
                withAnimation(still ? nil : .snappy(duration: 0.22)) { travel = 0 }
            })
            .sensoryFeedback(.impact(weight: .medium), trigger: action) { $1 != nil }
    }
}
