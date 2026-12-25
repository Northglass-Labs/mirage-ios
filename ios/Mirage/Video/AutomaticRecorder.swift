@preconcurrency import AVFoundation
import Synchronization

/// What the lens can deliver.
enum RecordingPlan: Sendable {
    case automatic, hdOnly

    var source: VideoQuality { self == .automatic ? .uhd30 : .hd30 }
}

struct RecordingStatus: Equatable, Sendable {
    /// Set for the last 30 seconds before recording stops by itself.
    let secondsRemaining: Int?
}

/// Recording stops short of each limit. An encoder still holds some data,
/// and the file gains an index at the end.
struct RecordingLimits: Sendable {
    var ultraBytes = VideoLimit.ultraBytes
    var bytes = VideoLimit.bytes
    var seconds = VideoQuality.hd30.maximumDurationMS / 1_000

    var ultraCutoff: Int { ultraBytes - min(2_000_000, ultraBytes / 2) }
    var cutoff: Int { bytes - min(4_000_000, bytes / 2) }
}

/// Records 1080p and, while the clip is short enough, 4K. Finishing keeps the best file
/// that fits and removes the other. Owned by the capture queue until finishing.
final class AutomaticRecorder {
    private let files: VideoFiles
    private let limits: RecordingLimits
    private let released: () -> CMTime?
    private let status: (RecordingStatus) -> Void
    let hd: VideoRecorder
    private(set) var ultra: VideoRecorder?
    private var full = false
    /// The clip had to end because no more sound arrived.
    private(set) var soundLost = false
    // Twice per second of video.
    private static let checkInterval = VideoQuality.hd30.fps / 2
    private var nextCheck = checkInterval
    // A quarter of a second.
    private static let allowedLag = VideoQuality.hd30.fps / 4
    private var sizes: [(frames: Int, bytes: Int)] = []
    private var secondsRemaining: Int?
    // Asking for free space can take a while, so it happens away from the
    // capture queue. This is nil until the answer arrives.
    private let freeSpace = FreeSpace()

    private final class FreeSpace: Sendable { let bytes = Mutex<Int64?>(.max) }

    private var recorders: [VideoRecorder] { [hd, ultra].compactMap(\.self) }
    var hasStarted: Bool { hd.hasStarted }
    var videoReady: Bool { recorders.allSatisfy(\.videoReady) }
    var audioReady: Bool { recorders.allSatisfy(\.audioReady) }
    var drainingAudio: Bool { recorders.contains(where: \.drainingAudio) }
    var audioComplete: Bool { recorders.allSatisfy(\.audioComplete) }
    func recent(at time: ContinuousClock.Instant) -> Bool { hd.recent(at: time) }

    /// `released` answers when the finger lifted, on the clock of the samples, or nil if it has not.
    init(files: VideoFiles, plan: RecordingPlan, audio: Bool, angle: CGFloat, front: Bool,
         limits: RecordingLimits = .init(), released: @escaping () -> CMTime? = { nil },
         status: @escaping (RecordingStatus) -> Void) throws {
        self.files = files
        self.limits = limits
        self.released = released
        self.status = status
        hd = try VideoRecorder(files: files, quality: .hd30, source: plan.source.dimensions, audio: audio,
                               angle: angle, front: front)
        if plan == .automatic {
            // A phone that cannot encode both still records 1080p.
            ultra = try? VideoRecorder(files: files, quality: .uhd30, audio: audio, angle: angle, front: front)
        }
    }

    func cancel() { for recorder in recorders { recorder.cancel() } }

    /// Returns true once, when the clip has to end.
    func appendVideo(_ sample: CMSampleBuffer) throws -> Bool {
        guard !full, !drainingAudio else { return false }
        let starting = !hasStarted
        try hd.appendVideo(sample)
        if starting, hasStarted { status(RecordingStatus(secondsRemaining: nil)) }
        if let ultra {
            // 1080p already has this frame, so losing 4K costs nothing.
            if (try? ultra.appendVideo(sample)) == nil ||
                ultra.frames > VideoQuality.uhd30.maximumDurationMS * VideoQuality.uhd30.fps / 1_000 { drop4K() }
        }
        if hd.soundLost {
            full = true
            soundLost = true
            return true
        }
        guard hd.frames >= nextCheck else { return false }
        nextCheck = hd.frames + Self.checkInterval
        if let ultra, ultra.bytes >= limits.ultraCutoff { drop4K() }
        full = checkRemaining() || lowOnSpace()
        return full
    }

    /// Returns true if the clip has to end, unless it is already ending.
    @discardableResult
    func appendAudio(_ sample: CMSampleBuffer) throws -> Bool {
        endSoundAtRelease()
        try hd.appendAudio(sample)
        if let ultra, (try? ultra.appendAudio(sample)) == nil || ultra.soundLost && !hd.soundLost { drop4K() }
        guard hd.soundLost, !full, !drainingAudio else { return false }
        full = true
        soundLost = true
        return true
    }

    func waitForAudio(until release: CMTime?) -> Bool {
        // Ask both, because this also ends the sound in each file.
        recorders.map { $0.waitForAudio(until: release) }.contains(true)
    }

    /// A clip that stops by itself keeps sound up to the end of its last frame, which is still
    /// ahead. The finger can lift before then.
    private func endSoundAtRelease() {
        if drainingAudio, let release = released() { _ = waitForAudio(until: release) }
    }

    /// The last sound is late. Finishing fills it with silence, so returns false only
    /// if there was never any sound.
    func drainTimedOut() -> Bool {
        endSoundAtRelease()
        if hd.audioComplete, ultra?.audioComplete == false { drop4K() }
        return hd.hasSound
    }

    private func drop4K() {
        ultra?.cancel()
        ultra = nil
    }

    private func checkRemaining() -> Bool {
        let bytes = hd.bytes, seconds = Double(hd.frames) / Double(VideoQuality.hd30.fps)
        // Quiet and busy scenes differ a lot. Judge by the last ten seconds, and
        // not before then, because the file first grows in bursts.
        sizes.append((hd.frames, bytes))
        if sizes.count > 21 { sizes.removeFirst() }
        // Frames can repeat, so leave a second before the format's longest clip.
        var left = Double(limits.seconds - 1) - seconds
        if sizes.count == 21, let old = sizes.first, bytes > old.bytes {
            let rate = Double(bytes - old.bytes) * Double(VideoQuality.hd30.fps) / Double(hd.frames - old.frames)
            left = min(left, Double(limits.cutoff - bytes) / rate)
        }
        if left <= 30 || secondsRemaining != nil {
            // The estimate can rise, but a countdown should not.
            let next = min(secondsRemaining ?? 30, max(0, Int(left.rounded(.up))))
            if next != secondsRemaining {
                secondsRemaining = next
                status(RecordingStatus(secondsRemaining: next))
            }
        }
        return left <= 0 || bytes >= limits.cutoff
    }

    // Sealing writes an encrypted copy before the clear file goes.
    private func lowOnSpace() -> Bool {
        let answer = freeSpace.bytes.withLock { value in
            defer { value = nil }
            return value
        }
        guard let answer else { return false }
        DispatchQueue.global(qos: .utility).async { [files, freeSpace] in
            // No answer says nothing about the space. The next check asks again.
            let bytes = (try? files.availableCapacity(files.root)) ?? .max
            freeSpace.bytes.withLock { $0 = bytes }
        }
        return answer < Int64(recorders.reduce(50_000_000) { $0 + $1.bytes })
    }

    /// Cancelling removes both files at once. iOS can suspend the app before a writer stops.
    func finish() async throws -> VideoDraft {
        let urls = recorders.map(\.url)
        return try await withTaskCancellationHandler { try await best() } onCancel: {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func best() async throws -> VideoDraft {
        defer { cancel() } // Removes the file that was not kept.
        // An encoder that fell behind can leave the 4K file without the end of the clip. 1080p has it then.
        let behind = ultra.map { hd.frames - $0.frames > Self.allowedLag } == true
        if !behind, let draft = try await finish4K() { return draft }
        do { return try await hd.finish() } catch {
            // A clip without its end is better than none.
            try Task.checkCancellation()
            guard behind, let draft = try await finish4K() else { throw error }
            return draft
        }
    }

    /// Returns nil if 4K failed or is too big.
    private func finish4K() async throws -> VideoDraft? {
        if let ultra {
            do {
                let draft = try await ultra.finish()
                if ultra.bytes <= limits.ultraBytes { return draft }
            } catch {}
        }
        try Task.checkCancellation()
        return nil
    }
}
