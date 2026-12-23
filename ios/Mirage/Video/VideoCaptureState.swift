import AVFoundation

enum VideoCaptureError: LocalizedError {
    case microphone, unsupported, insufficientSpace, insufficientSpaceToMute, interrupted, invalid, tooLarge

    var errorDescription: String? {
        switch self {
        case .microphone: "Record without sound or allow microphone access in Settings."
        case .unsupported: "This camera can’t record video. Switch cameras or take a photo."
        case .insufficientSpace: "Insufficient space for this video. Free up storage and try again."
        case .insufficientSpaceToMute:
            "Insufficient space to remove the sound. Unmute to send this video with sound, or free up storage and try again."
        case .interrupted: "Recording was interrupted. Hold again to record a new video."
        case .invalid: "Couldn’t finish this video. Try recording again."
        case .tooLarge: "This video is too large. Try a shorter recording."
        }
    }
}

struct VideoCaptureState {
    enum Phase { case idle, pressing, authorizing, prompting, starting, recording, locked, finishing }
    enum Action: Equatable { case none, photo, requestMicrophone, offerMuted, start(audio: Bool), cancel, finish }
    static let threshold = Duration.milliseconds(300)
    private(set) var phase = Phase.idle
    private(set) var generation: UUID?
    // A new press is on the shutter of a locked recording. Lifting it ends the clip.
    private var ending = false

    var isRecording: Bool { phase == .recording || phase == .locked }

    mutating func press() -> UUID? {
        if phase == .locked {
            ending = true
            return generation
        }
        guard phase == .idle else { return nil }
        generation = UUID()
        phase = .pressing
        return generation
    }

    mutating func hold(_ id: UUID, elapsed: Duration) -> Bool {
        guard generation == id, phase == .pressing, elapsed >= Self.threshold else { return false }
        phase = .authorizing
        return true
    }

    mutating func authorize(_ id: UUID, microphone: AVAuthorizationStatus, muted: Bool = false) -> Action {
        guard generation == id, phase == .authorizing else { return .none }
        if muted || microphone == .authorized {
            phase = .starting
            return .start(audio: !muted)
        }
        if microphone == .notDetermined {
            phase = .prompting
            return .requestMicrophone
        }
        cancel(id)
        return .offerMuted
    }

    mutating func promptEnded(_ id: UUID, granted: Bool) -> Action {
        guard generation == id, phase == .prompting else { return .none }
        cancel(id)
        return granted ? .none : .offerMuted
    }

    mutating func started(_ id: UUID) -> Bool {
        guard generation == id, phase == .starting else { return false }
        phase = .recording
        return true
    }

    mutating func release(_ id: UUID) -> Action {
        guard generation == id else { return .none }
        switch phase {
        case .pressing:
            cancel(id)
            return .photo
        case .starting, .authorizing, .prompting:
            cancel(id)
            return .cancel
        case .recording: return limit(id)
        case .locked: return ending ? limit(id) : .none
        case .idle, .finishing: return .none
        }
    }

    /// The finger that locks can lift without ending anything.
    mutating func lock(_ id: UUID) -> Bool {
        guard generation == id, phase == .recording else { return false }
        phase = .locked
        ending = false
        return true
    }

    /// iOS took the touch away, as it does when the app becomes inactive. That is no reason to
    /// lose a recording, and it must never take a photo.
    mutating func touchLost(_ id: UUID) -> Action {
        guard generation == id else { return .none }
        switch phase {
        case .pressing, .authorizing, .prompting, .starting:
            cancel(id)
            return .cancel
        case .recording: return limit(id)
        case .locked:
            ending = false
            return .none
        case .idle, .finishing: return .none
        }
    }

    mutating func limit(_ id: UUID) -> Action {
        guard generation == id, isRecording else { return .none }
        phase = .finishing
        return .finish
    }

    mutating func finished(_ id: UUID) -> Bool {
        guard generation == id, phase == .finishing else { return false }
        cancel(id)
        return true
    }

    mutating func cancel(_ id: UUID) {
        guard generation == id else { return }
        generation = nil
        phase = .idle
    }
}
