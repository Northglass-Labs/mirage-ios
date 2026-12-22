@preconcurrency import AVFoundation
import SwiftUI

struct Draft {
    let photo: SealedPhoto
    let image: CGImage

    nonisolated static func prepare(_ bytes: Data, framing: CGSize) async throws -> Draft {
        let photo = try PhotoCodec.prepare(bytes, framing: framing)
        return try Draft(photo: photo, image: PhotoCodec.render(photo))
    }
}

@MainActor @Observable
final class Camera {
    enum State { case starting, ready, denied, unavailable }
    private let device = CaptureDevice()
    private(set) var generation = UUID()
    private(set) var state = State.starting
    private(set) var front = false
    var reviewSize: CGSize = .zero
    fileprivate let surface = CameraSurface.Surface()

    init() {
        // Setting the preview session reconfigures AVFoundation. Do this once,
        // before start() can run, even if SwiftUI later replaces the host view.
        surface.preview.videoGravity = .resizeAspectFill
        surface.preview.session = device.session
    }

    #if DEBUG
    var synthetic: SyntheticScenario?
    #endif

    func start() async {
        let request = UUID()
        generation = request
        state = .starting
        #if DEBUG
        if let synthetic {
            state = synthetic == .denied ? .denied : .ready
            return
        }
        #endif
        let authorized = await AVCaptureDevice.requestAccess(for: .video)
        guard request == generation, !Task.isCancelled else { return }
        guard authorized else { state = .denied; return }
        let ready = await device.start(front: front)
        guard request == generation else { return }
        state = ready ? .ready : .unavailable
    }

    func flip() async {
        front.toggle()
        await start()
    }

    func stop() {
        generation = UUID()
        state = .starting
        device.stop()
    }

    func capture() async throws -> Data {
        guard state == .ready else { throw PhotoCodec.Failure.invalidImage }
        #if DEBUG
        if synthetic != nil { return try SyntheticScenario.jpeg() }
        #endif
        let request = generation
        let bytes = try await device.capture()
        guard request == generation else { throw CancellationError() }
        return bytes
    }
}

// After initial preview attachment, all session mutations run on queue.
private final class CaptureDevice: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "mirage.camera")
    private let output = AVCapturePhotoOutput()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var pending: [Int64: CheckedContinuation<Data, Error>] = [:]

    func start(front: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if session.isRunning { session.stopRunning() }
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video,
                                                           position: front ? .front : .back),
                      let input = try? AVCaptureDeviceInput(device: device) else {
                    return continuation.resume(returning: false)
                }
                session.beginConfiguration()
                session.sessionPreset = .photo
                for old in session.inputs { session.removeInput(old) }
                if session.canAddInput(input) { session.addInput(input) }
                if session.outputs.isEmpty, session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
                guard !session.inputs.isEmpty, let connection = output.connection(with: .video) else {
                    return continuation.resume(returning: false)
                }
                rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = front
                }
                session.startRunning()
                continuation.resume(returning: session.isRunning)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            for item in pending.values { item.resume(throwing: CancellationError()) }
            pending.removeAll()
            rotation = nil
            if session.isRunning { session.stopRunning() }
        }
    }

    func capture() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard session.isRunning, output.availablePhotoCodecTypes.contains(.jpeg) else {
                    return continuation.resume(throwing: PhotoCodec.Failure.invalidImage)
                }
                if let angle = rotation?.videoRotationAngleForHorizonLevelCapture,
                   let connection = output.connection(with: .video),
                   connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                pending[settings.uniqueID] = continuation
                output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let bytes = error == nil ? photo.fileDataRepresentation() : nil
        queue.async { [self] in
            guard let item = pending.removeValue(forKey: id) else { return }
            if let bytes { item.resume(returning: bytes) }
            else { item.resume(throwing: PhotoCodec.Failure.invalidImage) }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = settings.uniqueID
        queue.async { [self] in
            pending.removeValue(forKey: id)?.resume(throwing: PhotoCodec.Failure.invalidImage)
        }
    }
}

struct CameraSurface: UIViewRepresentable {
    let camera: Camera
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> UIView {
        // Each representable owns a new container. Only the live camera moves
        // the preview, so teardown of a departing host cannot disconnect it.
        let host = UIView()
        let surface = camera.surface
        surface.frame = host.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(surface)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {}
}
