import AVFoundation
import SwiftUI

/// Tells zooming from locking while a finger holds the shutter. Left and up are positive.
struct RecordingDrag {
    enum Axis { case undecided, zoom, lock }
    /// How far left of the shutter the padlock is.
    static let lockDistance: CGFloat = 72
    private(set) var axis = Axis.undecided

    mutating func update(_ travel: CGSize) -> (zoom: CGFloat, lock: CGFloat) {
        // The first clear movement decides for the whole press, so zooming never locks by accident.
        if axis == .undecided, max(abs(travel.width), abs(travel.height)) >= 12 {
            axis = travel.width > abs(travel.height) ? .lock : .zoom
        }
        switch axis {
        case .undecided: return (0, 0)
        case .zoom: return (travel.height, 0)
        case .lock: return (0, min(1, max(0, travel.width / Self.lockDistance)))
        }
    }
}

// Keep touch cancellation distinct from release. A page swipe, interrupted
// press or late finger lift after auto-stop must never trigger a still photo.
struct CameraShutter: UIViewRepresentable {
    var down: () -> UUID?
    /// Left and up are positive.
    var move: (UUID, CGSize) -> Void
    var up: (UUID) -> Void
    var cancel: (UUID) -> Void
    var activate: () -> Void
    var record: (() -> Void)?

    final class Control: UIControl {
        var actions: CameraShutter?
        private var press: UUID?
        private var start = CGPoint.zero

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            start = touch.location(in: nil)
            press = actions?.down()
            return press != nil
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard let press else { return false }
            // Window coordinates stay stable even when the recording UI changes.
            let point = touch.location(in: nil)
            actions?.move(press, CGSize(width: start.x - point.x, height: start.y - point.y))
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            if let press { actions?.up(press) }
            press = nil
        }

        override func cancelTracking(with event: UIEvent?) {
            if let press { actions?.cancel(press) }
            press = nil
        }

        override func accessibilityActivate() -> Bool {
            actions?.activate()
            return true
        }

        func install(_ actions: CameraShutter) {
            self.actions = actions
            accessibilityCustomActions = actions.record == nil ? nil : [
                UIAccessibilityCustomAction(name: "Start recording") { [weak self] _ in
                    guard let self, isEnabled, let start = self.actions?.record else { return false }
                    start()
                    return true
                }
            ]
        }
    }

    func makeUIView(context: Context) -> Control {
        let control = Control()
        control.isAccessibilityElement = true
        control.accessibilityTraits = .button
        return control
    }

    func updateUIView(_ view: Control, context: Context) {
        view.install(self)
        view.isEnabled = context.environment.isEnabled
    }
}

/// Covers the viewfinder while a recording is locked. A drag zooms, and cannot swipe the camera
/// away and lose the clip.
struct ZoomSurface: UIViewRepresentable {
    let zoom: CGFloat
    /// A drag starts over from a newly chosen lens.
    let lens: CGFloat
    var change: (CGFloat) -> Void

    final class Control: UIControl {
        var zoom: ((CGFloat) -> Void)?
        // Each drag continues from the last one.
        private var travel: CGFloat = 0
        private var lastY: CGFloat = 0
        private var lens: CGFloat = 1

        /// Choosing a lens starts over, also the one already chosen after a drag has moved away from it.
        func show(zoom: CGFloat, lens: CGFloat) {
            if lens != self.lens || (zoom == lens && !isTracking) { travel = 0 }
            self.lens = lens
        }

        private func move(_ distance: CGFloat) {
            travel = min(max(0, travel + distance), RecordingZoom.travel)
            zoom?(travel)
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            lastY = touch.location(in: nil).y
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            let y = touch.location(in: nil).y
            move(lastY - y)
            lastY = y
            return true
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            !(recognizer is UIPanGestureRecognizer)
        }

        // Leaving the camera would lose the clip, so nothing may change the page or go back meanwhile.
        private var paused: [UIGestureRecognizer] = []

        override func didMoveToWindow() {
            super.didMoveToWindow()
            for swipe in paused { swipe.isEnabled = true }
            paused = window == nil ? [] : swipes.filter(\.isEnabled)
            for swipe in paused { swipe.isEnabled = false }
        }

        private var swipes: [UIGestureRecognizer] {
            sequence(first: self as UIResponder, next: \.next).flatMap { responder -> [UIGestureRecognizer?] in
                if let pages = responder as? UIScrollView { return [pages.panGestureRecognizer] }
                guard let stack = responder as? UINavigationController else { return [] }
                guard #available(iOS 26, *) else { return [stack.interactivePopGestureRecognizer] }
                return [stack.interactivePopGestureRecognizer, stack.interactiveContentPopGestureRecognizer]
            }.compactMap(\.self)
        }

        override func accessibilityIncrement() { move(RecordingZoom.travel / 6) }
        override func accessibilityDecrement() { move(-RecordingZoom.travel / 6) }
    }

    func makeUIView(context: Context) -> Control {
        let control = Control()
        control.isAccessibilityElement = true
        control.accessibilityTraits = .adjustable
        control.accessibilityLabel = "Zoom"
        return control
    }

    func updateUIView(_ view: Control, context: Context) {
        view.zoom = change
        view.show(zoom: zoom, lens: lens)
        view.accessibilityValue = VideoElapsed.text(zoom: zoom)
    }
}

/// One button for each lens. The chosen one shows the zoom while a slide changes it.
struct LensPicker: View {
    let camera: Camera

    var body: some View {
        HStack(spacing: 4) {
            ForEach(camera.lenses, id: \.self) { lens in
                let chosen = lens == camera.lens
                Button { camera.choose(lens: lens) } label: {
                    Text(chosen ? LensZoom.text(camera.zoom) : LensZoom.text(lens))
                        .font(.footnote.bold().monospacedDigit())
                        .foregroundStyle(chosen ? Color.glow : .white)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: chosen ? 40 : 34, height: chosen ? 40 : 34)
                        .background(.black.opacity(chosen ? 0.72 : 0.5), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(LensZoom.text(lens)) lens")
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .animation(.snappy(duration: 0.2), value: camera.lens)
        .sensoryFeedback(.selection, trigger: camera.lens)
    }
}

/// Takes the place of the lens buttons once a pinch has left them. A tap goes back to the lens.
struct ZoomReadout: View {
    let camera: Camera

    var body: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { camera.endPinch() } } label: {
            Text(LensZoom.text(camera.zoom))
                .font(.subheadline.bold().monospacedDigit()).foregroundStyle(Color.glow)
                .padding(.horizontal, 14).frame(minWidth: 58, minHeight: 36)
                .background(.black.opacity(0.72), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityLabel("Zoom").accessibilityValue(LensZoom.text(camera.zoom))
        .accessibilityHint("Goes back to \(LensZoom.text(camera.lens))")
    }
}

/// Pinching the viewfinder. The pages behind it hold still meanwhile.
struct PinchZoom: UIGestureRecognizerRepresentable {
    let camera: Camera
    let enabled: Bool

    @MainActor final class Coordinator {
        var start: CGFloat = 1
        var paused: [UIGestureRecognizer] = []

        func resume() {
            for pan in paused { pan.isEnabled = true }
            paused = []
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer { UIPinchGestureRecognizer() }

    func updateUIGestureRecognizer(_ pinch: UIPinchGestureRecognizer, context: Context) {
        if pinch.isEnabled != enabled { pinch.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ pinch: UIPinchGestureRecognizer, context: Context) {
        let state = context.coordinator
        switch pinch.state {
        case .began:
            state.start = camera.zoom
            state.resume()
            let pages = sequence(first: pinch.view, next: { $0?.superview }).compactMap { ($0 as? UIScrollView)?.panGestureRecognizer }
            state.paused = pages.filter(\.isEnabled)
            for pan in state.paused { pan.isEnabled = false }
            camera.pinch(to: state.start * pinch.scale)
        case .changed: camera.pinch(to: state.start * pinch.scale)
        case .ended, .cancelled, .failed: state.resume()
        default: break
        }
    }
}

/// Sits left of the shutter. Sliding onto it locks the recording.
struct RecordingLock: View {
    let locked: Bool
    /// How far the finger has come, up to 1.
    let progress: CGFloat

    var body: some View {
        Image(systemName: locked ? "lock.fill" : "lock.open.fill")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(locked ? Color.ink : .white)
            .frame(width: 48, height: 48)
            .background(locked ? Color.glow : .black.opacity(0.72), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.3)))
            .overlay {
                Circle().inset(by: 1.5).trim(from: 0, to: locked ? 0 : progress)
                    .stroke(Color.glow, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .offset(x: -RecordingDrag.lockDistance)
            .allowsHitTesting(false)
            .accessibilityLabel("Recording locked")
            .accessibilityHidden(!locked)
    }

    /// iOS holds back haptics while the microphone records, unless asked for a moment.
    @MainActor static func confirm() {
        AccessibilityNotification.Announcement("Recording locked").post()
        let audio = AVAudioSession.sharedInstance()
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(false)
        }
    }
}

struct VideoRing: View {
    let recording: Bool
    let preparing: Bool

    var body: some View {
        ZStack {
            if recording {
                Circle().strokeBorder(.red, lineWidth: 5)
                RoundedRectangle(cornerRadius: 8).fill(.red).frame(width: 42, height: 42)
            } else {
                Circle().strokeBorder(Color.glow, lineWidth: 4)
                Circle().fill(.white).padding(8)
                if preparing { ProgressView().tint(.ink) }
            }
        }.allowsHitTesting(false)
    }
}

struct VideoElapsed: View {
    let started: ContinuousClock.Instant
    let zoom: CGFloat
    let secondsRemaining: Int?

    static func text(_ seconds: Int) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
    static func text(zoom: CGFloat) -> String { String(format: "%.1f×", zoom) }

    var body: some View {
        // Large text needs a second line for the countdown.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content }
            VStack(spacing: 8) { content }
        }
        .font(.headline.monospacedDigit())
    }

    @ViewBuilder private var content: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let time = Self.text(Int(started.duration(to: .now).components.seconds))
            let magnification = Self.text(zoom: zoom)
            HStack(spacing: 10) {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(time)
                if zoom > 1 { Text(magnification).foregroundStyle(Color.glow) }
            }
            .pill()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Recording time")
            .accessibilityValue(zoom > 1 ? "\(time), \(magnification)" : time)
        }
        if let secondsRemaining {
            Text("Ends in \(secondsRemaining) s")
                .pill()
                .accessibilityLabel("Recording ends in \(secondsRemaining) second\(secondsRemaining == 1 ? "" : "s")")
        }
    }
}

private extension View {
    func pill() -> some View {
        fixedSize()
            .padding(.vertical, 5).padding(.horizontal, 12).frame(minHeight: 44)
            .background(.black.opacity(0.72), in: Capsule())
    }
}
