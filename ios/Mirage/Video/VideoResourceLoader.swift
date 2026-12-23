@preconcurrency import AVFoundation
import UniformTypeIdentifiers

// Decryption and disk I/O are serialized away from UI and AVFoundation callbacks.
// Return small independent slices so retaining a response cannot pin an entire part.
private actor VideoBuffer {
    private let video: SealedVideo
    private let root: URL
    private let read: VideoResourceLoader.Read
    private var cache: [(start: Int64, bytes: Data)] = []

    init(video: SealedVideo, root: URL, read: @escaping VideoResourceLoader.Read) {
        self.video = video
        self.root = root
        self.read = read
    }

    func next(_ range: Range<Int64>, total: Int64) throws -> Data {
        try Task.checkCancellation()
        let stride = Int64(VideoManifest.clearPartSize)
        let start = range.lowerBound / stride * stride
        let end = min(total, start + stride)
        if let index = cache.firstIndex(where: { $0.start == start }) {
            cache.append(cache.remove(at: index))
        } else {
            if cache.count == 2 { cache.removeFirst() }
            let bytes = try read(start..<end, video, root)
            try Task.checkCancellation()
            guard bytes.count == end - start else { throw VideoParts.Failure.invalidPart }
            cache.append((start, bytes))
        }
        let limit = min(end, range.upperBound, range.lowerBound + 128 * 1024)
        return cache[cache.count - 1].bytes.subdata(in: Int(range.lowerBound - start)..<Int(limit - start))
    }
}

@MainActor
final class VideoResourceLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    typealias Read = @Sendable (Range<Int64>, SealedVideo, URL) throws -> Data
    private let url = URL(string: "mirage-video://local/\(UUID().uuidString).mp4")!
    let total: Int64
    private let authorized: () -> Bool
    private var buffer: VideoBuffer?
    /// The video got closer to its first frame.
    var onProgress: (() -> Void)?
    private var requests: [AVAssetResourceLoadingRequest: Task<Void, Never>] = [:]

    init(video: SealedVideo, root: URL, read: @escaping Read, authorized: @escaping () -> Bool) throws {
        total = Int64(try video.manifest.validate())
        buffer = VideoBuffer(video: video, root: root, read: read)
        self.authorized = authorized
    }

    func makeAsset() -> AVURLAsset {
        // Force MP4 parsing even for a hostile playlist. The system may resolve
        // only references within this one container, including on the same host.
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetOverrideMIMETypeKey: "video/mp4",
            AVURLAssetPreferPreciseDurationAndTimingKey: true
        ])
        asset.resourceLoader.setDelegate(self, queue: .main)
        return asset
    }

    // AVFoundation may ask past EOF before it learns the length. Return the
    // available suffix. Only an explicit request to end may ignore length.
    static func range(offset: Int64, current: Int64, length: Int, toEnd: Bool, total: Int64) throws -> Range<Int64> {
        guard total > 0, total <= VideoParts.maximumClearSize,
              offset >= 0, offset <= current, current <= total else { throw VideoParts.Failure.invalidRange }
        if toEnd { return current..<total }
        guard length > 0, length <= Int64.max - offset else { throw VideoParts.Failure.invalidRange }
        let end = min(offset + Int64(length), total)
        guard current <= end else { throw VideoParts.Failure.invalidRange }
        return current..<end
    }

    func respond(to range: Range<Int64>, send: (Data) throws -> Void) async throws {
        guard range.lowerBound >= 0, range.upperBound <= total else { throw VideoParts.Failure.invalidRange }
        var offset = range.lowerBound
        while offset < range.upperBound {
            try Task.checkCancellation()
            guard let buffer, authorized() else { throw CancellationError() }
            let data = try await buffer.next(offset..<range.upperBound, total: total)
            try Task.checkCancellation()
            guard self.buffer === buffer, authorized() else { throw CancellationError() }
            try send(data)
            offset += Int64(data.count)
            onProgress?()
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard buffer != nil, authorized(), request.request.url == url, !request.isCancelled,
              request.contentInformationRequest != nil || request.dataRequest != nil else { return false }
        if let info = request.contentInformationRequest {
            let type = UTType.mpeg4Movie.identifier
            if let allowed = info.allowedContentTypes, !allowed.isEmpty, !allowed.contains(type) { return false }
            info.contentType = type
            info.contentLength = total
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = true
        }
        requests[request] = Task { [weak self] in
            guard let self else { return }
            defer { self.requests[request] = nil }
            do {
                if let data = request.dataRequest {
                    let range = try Self.range(offset: data.requestedOffset, current: data.currentOffset,
                                               length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource,
                                               total: total)
                    try await respond(to: range) { bytes in
                        guard !request.isCancelled else { throw CancellationError() }
                        data.respond(with: bytes)
                    }
                }
                guard !Task.isCancelled, !request.isCancelled, authorized() else { throw CancellationError() }
                request.finishLoading()
            } catch {
                if !request.isCancelled, !request.isFinished { request.finishLoading(with: error) }
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: request)?.cancel()
    }

    func cancel() {
        buffer = nil
        onProgress = nil
        let pending = requests
        requests.removeAll()
        for (request, task) in pending {
            task.cancel()
            if !request.isCancelled, !request.isFinished { request.finishLoading(with: CancellationError()) }
        }
    }
}
