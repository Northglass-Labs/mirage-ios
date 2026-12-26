@preconcurrency import AVFoundation
import SwiftUI

/// Portrait video fills the screen, as the camera preview did. Anything else is fitted.
enum VideoFraming {
    /// The camera stores every clip sideways, so only the transform tells how it was held.
    static func picture(stored: CGSize, transform: CGAffineTransform) -> CGSize {
        CGRect(origin: .zero, size: stored).applying(transform).size
    }

    static func gravity(for picture: CGSize) -> AVLayerVideoGravity {
        picture.height > picture.width ? .resizeAspectFill : .resizeAspect
    }

    /// Where the layer puts the picture. Part of one that fills the screen can be outside it.
    static func frame(for picture: CGSize, in screen: CGSize) -> CGRect {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        let across = screen.width / picture.width, down = screen.height / picture.height
        let scale = gravity(for: picture) == .resizeAspectFill ? max(across, down) : min(across, down)
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        return CGRect(x: (screen.width - size.width) / 2, y: (screen.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}

/// A single presentation. Never reuse an item, layer or loader for a replay.
@MainActor @Observable
final class VideoPlayer {
    let layer = AVPlayerLayer()
    let loader: VideoResourceLoader
    private nonisolated let output: AVPlayer
    private var asset: AVURLAsset?
    private let metadata: VideoMetadata
    private let playback: VideoPlayback
    private let authorized: () -> Bool
    private let finished: (VideoPlayer, Bool) -> Void
    var marks: SnapMarks { metadata.marks }
    /// Known once the clip is about to play.
    private(set) var picture: CGSize?
    private var started = false
    private var status: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []
    var onFirstFrame: (() -> Void)?
    /// Held for a moment, as with a finger on a story.
    @ObservationIgnored var isPaused = false {
        didSet {
            guard isPaused != oldValue, layer.player != nil else { return }
            if isPaused { output.pause() } else { resume() }
        }
    }
    /// How much of it has played, from 0 to 1.
    var progress: Double {
        let seconds = output.currentTime().seconds
        return seconds.isFinite ? min(1, max(0, seconds * 1000 / Double(metadata.durationMS))) : 0
    }

    /// What is on its surface now.
    var snapshot: CGImage? {
        guard let surface = layer.superlayer?.delegate as? UIView, surface.window != nil else { return nil }
        return UIGraphicsImageRenderer(bounds: surface.bounds).image { _ in
            surface.drawHierarchy(in: surface.bounds, afterScreenUpdates: false)
        }.cgImage
    }

    // allowsExternalPlayback governs video. Check the separate audio route too.
    nonisolated static var usesAirPlay: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    init(video: SealedVideo, root: URL, metadata: VideoMetadata, playback: VideoPlayback,
         read: @escaping VideoResourceLoader.Read, authorized: @escaping () -> Bool,
         finished: @escaping (VideoPlayer, Bool) -> Void) throws {
        self.metadata = metadata
        self.playback = playback
        self.authorized = authorized
        self.finished = finished
        output = AVPlayer()
        loader = try VideoResourceLoader(video: video, root: root, read: read, authorized: authorized)
    }

    // Only the mounted full-screen view starts playback.
    func play() async {
        guard !started, authorized() else { return }
        started = true
        loader.onProgress?()
        let asset = loader.makeAsset()
        self.asset = asset
        do {
            let picture = try await Self.validate(asset, metadata: metadata, bytes: Int(loader.total))
            try Task.checkCancellation()
            guard self.asset === asset, authorized(), !Self.usesAirPlay else { throw CancellationError() }
            let item = AVPlayerItem(asset: asset)
            output.allowsExternalPlayback = false
            output.audiovisualBackgroundPlaybackPolicy = .pauses
            output.actionAtItemEnd = .pause
            watch(item)
            output.replaceCurrentItem(with: item)
            // Frame the picture before the layer has anything to show.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.videoGravity = VideoFraming.gravity(for: picture)
            layer.player = output
            CATransaction.commit()
            self.picture = picture
            resume()
        } catch {
            if self.asset === asset { finished(self, true) }
        }
    }

    /// Returns the size of the picture as it was held.
    static func validate(_ asset: AVURLAsset, metadata: VideoMetadata, bytes: Int) async throws -> CGSize {
        let (playable, protected, length, tracks) = try await asset.load(.isPlayable, .hasProtectedContent, .duration, .tracks)
        try VideoDraft.checkBounds(bytes: bytes, duration: length, quality: metadata.quality)
        guard playable, !protected, Int((length.seconds * 1000).rounded()) == metadata.durationMS,
              tracks.count == (metadata.hasAudio ? 2 : 1),
              let video = tracks.first(where: { $0.mediaType == .video }) else { throw Viewer.Failure.unavailable }
        let (formats, rate, time, matrix) = try await video.load(
            .formatDescriptions, .nominalFrameRate, .timeRange, .preferredTransform
        )
        let quality = metadata.quality
        let size = CGSize(width: quality.width, height: quality.height)
        let frame = CGRect(origin: .zero, size: size).applying(matrix)
        let portrait = CGSize(width: size.height, height: size.width)
        guard formats.count == 1, let format = formats.first, format.mediaSubType == .hevc,
              format.dimensions.width == quality.width, format.dimensions.height == quality.height,
              CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                as? String == AVVideoTransferFunction_ITU_R_709_2,
              abs(rate - Float(quality.fps)) < 0.1, time.start == .zero,
              abs((time.duration - length).seconds) < 0.002,
              frame.origin == .zero, frame.size == size || frame.size == portrait,
              abs(matrix.a * matrix.d - matrix.b * matrix.c) == 1 else { throw Viewer.Failure.unavailable }
        if metadata.hasAudio {
            guard let audio = tracks.first(where: { $0.mediaType == .audio }) else { throw Viewer.Failure.unavailable }
            let (descriptions, timing) = try await audio.load(.formatDescriptions, .timeRange)
            guard descriptions.count == 1, let format = descriptions.first,
                  format.mediaSubType.rawValue == kAudioFormatMPEG4AAC,
                  let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  stream.mChannelsPerFrame == 1, stream.mSampleRate == Double(VideoAudioTiming.sampleRate),
                  timing.duration > .zero, timing.start >= .zero, timing.start <= VideoAudioTiming.startup,
                  abs((timing.end - length).seconds) <= VideoAudioTiming.packet.seconds
            else { throw Viewer.Failure.unavailable }
        }
        return frame.size
    }

    private func watch(_ item: AVPlayerItem) {
        status = item.observe(\.status) { [weak self] item, _ in
            if item.status == .failed { Task { @MainActor in self?.ended(failed: true) } }
            else if item.status == .readyToPlay { Task { @MainActor in self?.ready() } }
        }
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification,
                     AVPlayerItem.playbackStalledNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.ended(failed: name != AVPlayerItem.didPlayToEndTimeNotification) }
            }
            observers.append(token)
        }
    }

    /// It can play now, so more bytes bring the first frame no closer.
    private func ready() {
        loader.onProgress?()
        loader.onProgress = nil
    }

    private func ended(failed: Bool) {
        guard let player = layer.player else { return }
        guard !failed, playback == .loop, authorized() else {
            finished(self, failed)
            return
        }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] complete in
            Task { @MainActor in
                guard let self, self.layer.player != nil else { return }
                guard complete, self.authorized(), !Self.usesAirPlay else { self.finished(self, true); return }
                self.resume()
            }
        }
    }

    // Muting is permanent for this presentation. A racing play or seek
    // completion cannot unmute the player or leave it running after revocation.
    private func resume() {
        guard !output.isMuted, !isPaused, authorized() else { return }
        output.play()
        if output.isMuted || !authorized() { silence() }
    }

    fileprivate func displayedFrame() {
        guard layer.player === output, output.currentItem?.status == .readyToPlay,
              !output.isMuted, authorized(), !Self.usesAirPlay else { return }
        let notify = onFirstFrame
        onFirstFrame = nil
        notify?()
    }

    // These AVPlayer operations are nonisolated. Never wait for the main
    // actor, touch the layer, or hold a lock while calling AVFoundation.
    nonisolated func silence() {
        output.isMuted = true
        output.pause()
    }

    func stop() {
        silence()
        onFirstFrame = nil
        started = true
        layer.player = nil
        layer.removeFromSuperlayer()
        status = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        output.currentItem?.cancelPendingSeeks()
        output.replaceCurrentItem(with: nil)
        loader.cancel()
        asset?.cancelLoading()
        asset?.resourceLoader.setDelegate(nil, queue: nil)
        asset = nil
    }
}

struct VideoSurface: UIViewRepresentable {
    let video: VideoPlayer

    final class Surface: UIView {
        weak var videoLayer: AVPlayerLayer?
        weak var video: VideoPlayer?
        private var displayLink: CADisplayLink?

        // A player can decode offscreen. Wait for the mounted surface and
        // a ready frame to coincide on a display refresh, including late mounts.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            displayLink?.invalidate()
            displayLink = nil
            guard window != nil, video?.onFirstFrame != nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(checkFirstFrame))
            displayLink = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func checkFirstFrame() {
            defer {
                if video?.onFirstFrame == nil {
                    displayLink?.invalidate()
                    displayLink = nil
                }
            }
            guard let video, video.layer.superlayer === layer, video.layer.isReadyForDisplay,
                  !video.layer.isHidden, video.layer.opacity > 0, !video.layer.bounds.isEmpty,
                  let window, window.windowScene?.activationState == .foregroundActive,
                  convert(bounds, to: window).intersects(window.bounds) else { return }
            var ancestor: UIView? = self
            while let view = ancestor {
                guard !view.isHidden, view.alpha > 0 else { return }
                ancestor = view.superview
            }
            video.displayedFrame()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // A layer without a view animates its own size, and the video is drawn too large until that ends.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        surface.videoLayer = video.layer
        surface.video = video
        surface.layer.addSublayer(video.layer)
        return surface
    }

    func updateUIView(_ view: Surface, context: Context) {}
}
