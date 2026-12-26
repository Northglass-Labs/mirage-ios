@preconcurrency import AVFoundation
import SwiftUI
import Synchronization

/// A local recording is already validated. It never goes through the received
/// viewer or acquires a replay grant. Each interruption retires one AVPlayer.
@MainActor @Observable
final class VideoReview {
    enum CapabilityError {
        case updateRequired, checkFailed

        func message(friend: String?) -> String {
            switch self {
            case .updateRequired:
                if let friend { return "Ask \(Notice.unbroken(friend)) to update and open Mirage." }
                return "Ask the group to update and open Mirage."
            case .checkFailed:
                return "Can’t check video support. Check your connection and verification."
            }
        }
    }
    var capabilityError: CapabilityError?
    let draft: VideoDraft
    /// The recording ended early because something took the microphone.
    let soundLost: Bool
    let layer = AVPlayerLayer()
    var playback = VideoPlayback.loop
    private(set) var muted: Bool
    private(set) var playing = false
    private(set) var failed = false
    private var discarded = false
    /// The app became inactive. Nothing starts until the session knows that it is back to stay.
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var output: Output?
    private var access: ViewingAccess?
    var hasAccess: Bool { access?.isValid != false }
    var submission: Task<Void, Never>?
    /// The app was left while this was being sent. The clip is gone then, unless it was queued in time.
    @ObservationIgnored var isLost = false

    // Muting for export uses volume. isMuted is a permanent stop signal,
    // including while a seek is completing on another thread.
    @MainActor private final class Output {
        nonisolated let player = AVPlayer()
        nonisolated let access = Mutex<ViewingAccess?>(nil)
        private let layer: AVPlayerLayer
        var status: NSKeyValueObservation?
        var observers: [NSObjectProtocol] = []

        init(layer: AVPlayerLayer) { self.layer = layer }

        nonisolated func silence() {
            player.isMuted = true
            player.pause()
        }

        func stop() {
            silence()
            if layer.player === player { layer.player = nil }
            status = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            player.currentItem?.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
        }
    }

    init(_ draft: VideoDraft, access: ViewingAccess?, soundLost: Bool = false) {
        self.draft = draft
        self.soundLost = soundLost
        self.access = access
        muted = !draft.hasAudio
        layer.videoGravity = VideoFraming.gravity(for: draft.picture)
    }

    deinit {
        draft.discard()
        if let output {
            output.silence()
            if Thread.isMainThread { MainActor.assumeIsolated { output.stop() } }
            else { Task { @MainActor in output.stop() } }
        }
    }

    func bind(_ access: ViewingAccess?) {
        let revoked = !hasAccess
        self.access = access
        output?.access.withLock { $0 = access }
        if access?.isValid == false { stop() }
        else if revoked {
            // A fresh review can restore the first frame. Never resume sound
            // automatically after the original viewing grant was revoked.
            stop()
            prepare(autoplay: false)
        }
    }

    func toggleMute() {
        guard draft.hasAudio else { return }
        muted.toggle()
        output?.player.volume = muted ? 0 : 1
    }

    func start() {
        guard !suspended else { return }
        prepare(autoplay: true)
    }

    private func prepare(autoplay: Bool) {
        guard !discarded, output == nil, submission == nil, hasAccess else { return }
        guard !VideoPlayer.usesAirPlay else { failed = true; return }
        let asset = AVURLAsset(url: draft.url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetOverrideMIMETypeKey: "video/mp4"
        ])
        let item = AVPlayerItem(asset: asset)
        let output = Output(layer: layer)
        self.output = output
        output.access.withLock { $0 = access }
        let player = output.player
        player.allowsExternalPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        player.actionAtItemEnd = .pause
        player.volume = muted ? 0 : 1
        failed = false
        observe(item, output: output)
        player.replaceCurrentItem(with: item)
        layer.player = player
        if autoplay { resume(output) }
    }

    private func observe(_ item: AVPlayerItem, output: Output) {
        let center = NotificationCenter.default
        for event in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereLostNotification,
                      AVAudioSession.routeChangeNotification, ViewingAccess.revoked] {
            output.observers.append(center.addObserver(forName: event, object: nil, queue: nil) { [weak self, weak output] note in
                guard let output else { return }
                if event == ViewingAccess.revoked {
                    guard let token = note.object as? ViewingAccess, output.access.withLock({ $0 === token }) else { return }
                } else if event == AVAudioSession.routeChangeNotification {
                    let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                            VideoPlayer.usesAirPlay else { return }
                }
                output.silence()
                Task { @MainActor in if self?.output === output { self?.stop() } }
            })
        }
        output.status = item.observe(\.status) { [weak self, weak output] item, _ in
            if item.status == .failed {
                Task { @MainActor in
                    if let output, self?.output === output { self?.stop(); self?.failed = true }
                }
            }
        }
        for event in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification,
                      AVPlayerItem.playbackStalledNotification] {
            output.observers.append(center.addObserver(forName: event, object: item, queue: .main) { [weak self, weak output] _ in
                MainActor.assumeIsolated {
                    guard let self, let output, self.output === output else { return }
                    guard event == AVPlayerItem.didPlayToEndTimeNotification else {
                        self.stop()
                        self.failed = true
                        return
                    }
                    if self.playback == .loop { self.replay() }
                    else { self.playing = false }
                }
            })
        }
    }

    func replay() {
        guard let output else { start(); return }
        output.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            Task { @MainActor in
                guard let self, self.output === output, done else { return }
                self.resume(output)
            }
        }
    }

    private func resume(_ output: Output) {
        let player = output.player
        guard !player.isMuted, hasAccess, !VideoPlayer.usesAirPlay else { stop(); return }
        playing = true
        player.play()
        if player.isMuted || access?.isValid == false { stop() }
    }

    func stop() {
        output?.stop()
        playing = false
        output = nil
    }

    /// The app is inactive. Nothing plays, and a send that isn't queued yet stops.
    func suspend() {
        submission?.cancel()
        suspended = true
        stop()
    }

    /// Lets the preview start again. It is up to the caller to start it if it is on screen.
    func resume() { suspended = false }

    func discard() {
        discarded = true
        submission?.cancel()
        submission = nil
        stop()
        draft.discard()
    }
}

struct VideoReviewSurface: UIViewRepresentable {
    let review: VideoReview

    func makeUIView(context: Context) -> VideoSurface.Surface {
        let view = VideoSurface.Surface()
        view.videoLayer = review.layer
        view.layer.addSublayer(review.layer)
        return view
    }

    func updateUIView(_ view: VideoSurface.Surface, context: Context) {}
}
