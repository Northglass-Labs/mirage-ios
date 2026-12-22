import AVFoundation
import SwiftUI

extension VideoQuality {
    var label: String { self == .uhd30 ? "4K · 30 fps" : "1080p · 60 fps" }
    var estimate: String { self == .uhd30 ? "About 201 MiB per minute" : "About 87 MiB per minute" }
}

struct VideoQualityPicker: View {
    let supported: Set<VideoQuality>
    let selected: VideoQuality?
    let choose: (VideoQuality) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(VideoQuality.allCases.filter(supported.contains), id: \.self) { item in
                    Button {
                        choose(item)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.label).font(.headline).foregroundStyle(.white)
                                Text(item.estimate).font(.subheadline).foregroundStyle(Color.muted)
                            }
                            Spacer()
                            if selected == item { Image(systemName: "checkmark") }
                        }.padding(.vertical, 6)
                    }
                    .accessibilityLabel(item.label)
                    .accessibilityValue(item.estimate)
                    .accessibilityAddTraits(item == selected ? .isSelected : [])
                }
                if supported.isEmpty {
                    Text("This camera doesn’t support either video quality. You can still take photos.")
                } else if selected == nil {
                    Text("Switch cameras to keep your current quality, or choose a supported format here.")
                }
            }
            .navigationTitle("Video quality")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

// Keep touch cancellation distinct from release. A page swipe, interrupted
// press or late finger lift after auto-stop must never trigger a still photo.
struct CameraShutter: UIViewRepresentable {
    var down: () -> UUID?
    var up: (UUID) -> Void
    var cancel: (UUID) -> Void
    var activate: () -> Void

    final class Control: UIControl {
        var actions: CameraShutter?
        var press: UUID?

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            press = actions?.down()
            return press != nil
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
    }

    func makeUIView(context: Context) -> Control {
        let control = Control()
        control.isAccessibilityElement = true
        control.accessibilityTraits = .button
        return control
    }

    func updateUIView(_ view: Control, context: Context) {
        view.actions = self
        view.isEnabled = context.environment.isEnabled
    }
}

struct VideoRing: View {
    let started: ContinuousClock.Instant?
    let preparing: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: started == nil)) { _ in
            let elapsed = started.map { $0.duration(to: .now).components }
            let seconds = min(60, Int(elapsed?.seconds ?? 0))
            let fraction = Double(elapsed?.attoseconds ?? 0) / 1e18
            ZStack {
                Circle().strokeBorder(Color.glow, lineWidth: 4)
                if started != nil {
                    Circle().inset(by: 2).trim(from: 0, to: min(1, (Double(seconds) + fraction) / 60))
                        .stroke(.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    RoundedRectangle(cornerRadius: 8).fill(.red).frame(width: 42, height: 42)
                } else {
                    Circle().fill(.white).padding(8)
                    if preparing { ProgressView().tint(.ink) }
                }
            }
        }.allowsHitTesting(false)
    }
}

struct VideoElapsed: View {
    let started: ContinuousClock.Instant

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let seconds = min(60, Int(started.duration(to: .now).components.seconds))
            let time = String(format: "%d:%02d", seconds / 60, seconds % 60)
            Text(time)
                .font(.headline.monospacedDigit()).fixedSize()
                .padding(.vertical, 5).padding(.horizontal, 12).frame(minHeight: 44)
                .background(.black.opacity(0.72), in: Capsule())
                .accessibilityLabel("Recording time").accessibilityValue(time)
        }
    }
}
