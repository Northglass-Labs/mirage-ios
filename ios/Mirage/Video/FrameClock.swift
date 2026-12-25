import CoreMedia

/// Places camera frames in evenly spaced slots. Slots are measured from the first frame,
/// so a camera clock that drifts costs one repeated or skipped image now and then. The
/// picture is never further from the sound than one frame, except after a busy encoder:
/// until the slots it missed are filled, an image can land in an earlier one.
struct FrameClock {
    enum Step: Equatable { case skip, write(repeats: Int), gap }

    private let fps: Int
    private let maximumGap: CMTime
    /// The latest frame from the camera, whether or not it was written.
    private var last: CMTime?
    private(set) var origin: CMTime?
    /// Slots filled so far, including repeats.
    private(set) var frames = 0

    init(fps: Int, maximumGap: Duration = .milliseconds(250)) {
        self.fps = fps
        self.maximumGap = CMTime(seconds: maximumGap / .seconds(1), preferredTimescale: 1_000_000)
    }

    var duration: CMTime { CMTime(value: Int64(frames), timescale: Int32(fps)) }

    mutating func accept(_ time: CMTime) -> Step {
        guard time.isNumeric else { return .gap }
        if let last, CMTimeAbsoluteValue(time - last) > maximumGap { return .gap }
        last = time
        let first = origin ?? time
        origin = first
        // Drift slowly crosses the middle of a slot. Some slack stops jitter
        // from repeating and skipping images in turn while it does.
        let ahead = (time - first).seconds * Double(fps) - Double(frames)
        if ahead < -0.75 { return .skip }
        let repeats = ahead > 0.75 ? Int(ahead.rounded()) : 0
        frames += repeats + 1
        return .write(repeats: repeats)
    }

    /// The camera delivered this frame, and the encoder was too busy to take it. It fills no slot, but the
    /// camera is still running. A frame that comes after a gap says nothing, so that the gap still counts.
    /// Returns whether it says so.
    mutating func skip(_ time: CMTime) -> Bool {
        guard let last, time.isNumeric, CMTimeAbsoluteValue(time - last) <= maximumGap else { return false }
        self.last = time
        return true
    }

    /// Return the newest slots if the encoder could not take them. The next frame fills them.
    mutating func giveBack(_ slots: Int) { frames -= slots }
}
