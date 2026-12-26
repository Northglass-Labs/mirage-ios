@preconcurrency import AVFoundation
import CryptoKit
import ImageIO
import Photos
import Synchronization
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Mirage

/// Keeps what Photos would have, and never touches the real library.
actor FakeLibrary: PhotoLibrary {
    private(set) var asked = 0
    private(set) var photos: [Data] = []
    private(set) var videos: [URL] = []
    private(set) var attempts = 0
    private var granted = true
    private var failure: Error?
    private var duringAsk: (@Sendable () async -> Void)?
    private var duringAdd: (@Sendable () async -> Void)?
    var added: Int { photos.count + videos.count }

    func deny() { granted = false }
    func allow() { granted = true }
    func fail(_ error: Error?) { failure = error }
    func whileAsking(_ action: (@Sendable () async -> Void)?) { duringAsk = action }
    func whileAdding(_ action: (@Sendable () async -> Void)?) { duringAdd = action }

    func authorize() async -> Bool {
        asked += 1
        await duringAsk?()
        return granted
    }

    func addPhoto(_ jpeg: Data) async throws {
        try await add()
        photos.append(jpeg)
    }

    func addVideo(_ file: URL) async throws {
        try await add()
        let copy = URL.temporaryDirectory.appending(path: "saved-" + UUID().uuidString + ".mp4")
        try FileManager.default.copyItem(at: file, to: copy)
        videos.append(copy)
    }

    private func add() async throws {
        attempts += 1
        await duringAdd?()
        if let failure { throw failure }
    }

    func clear() {
        for file in videos { try? FileManager.default.removeItem(at: file) }
        videos = []
    }
}

/// A value that closures share.
final class Shared<T: Sendable>: Sendable {
    private let state: Mutex<T>
    init(_ value: T) { state = Mutex(value) }
    var value: T {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
    func update(_ change: (inout T) -> Void) { state.withLock { change(&$0) } }
}

/// Short real clips from the recorder, with a different brightness in each corner and a tone.
enum TestClip {
    static func record(_ files: VideoFiles, quality: VideoQuality = .hd30, angle: CGFloat = 90, front: Bool = false,
                       audio: Bool = true, frames: Int = 15) async throws -> VideoDraft {
        let recorder = try VideoRecorder(files: files, quality: quality, audio: audio, angle: angle, front: front)
        let image = try picture(quality)
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                    formatDescriptionOut: &format), noErr)
        for index in 0..<frames {
            while !recorder.videoReady || !recorder.audioReady { try await Task.sleep(for: .milliseconds(5)) }
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(quality.fps)),
                                            presentationTimeStamp: CMTime(value: Int64(index), timescale: Int32(quality.fps)),
                                            decodeTimeStamp: .invalid)
            try recorder.appendVideo(CMSampleBuffer(imageBuffer: image, formatDescription: XCTUnwrap(format),
                                                    sampleTiming: timing))
            let count = 48_000 / quality.fps
            if audio { try recorder.appendAudio(tone(from: index * count, count: count)) }
        }
        return try await recorder.finish()
    }

    private static func picture(_ quality: VideoQuality) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, quality.width, quality.height,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, options, &pixel), kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, plane)).assumingMemoryBound(to: UInt8.self)
            let height = CVPixelBufferGetHeightOfPlane(image, plane), stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            for y in 0..<height {
                for half in 0..<2 {
                    let corner = (y < height / 2 ? 0 : 2) + half
                    // Some color in each corner too, so a wrong matrix would show.
                    memset(base + y * stride + half * quality.width / 2, Int32(plane == 0 ? 50 + 50 * corner : 118 + 8 * corner),
                           quality.width / 2)
                }
            }
        }
        return image
    }

    private static func tone(from start: Int, count: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1,
                                                 interleaved: true))
        let data = try CMBlockBuffer(length: count * 2, flags: .assureMemoryNow)
        let samples = (0..<count).map { Int16(12_000 * sin(Double(start + $0) * 2 * .pi * 440 / 48_000)) }
        try samples.withUnsafeBytes { try data.replaceDataBytes(with: $0) }
        return try CMSampleBuffer(dataBuffer: data, formatDescription: format.formatDescription, numSamples: count,
                                  presentationTimeStamp: CMTime(value: Int64(start), timescale: 48_000),
                                  packetDescriptions: [])
    }
}

/// A frame as a player shows it, in the colors of the clip.
struct ClipFrame {
    let width: Int, height: Int
    var bytes: [UInt8]
    let space: CGColorSpace
    var size: CGSize { CGSize(width: width, height: height) }

    init(_ url: URL, at seconds: Double = 0.2) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        width = image.width
        height = image.height
        space = try XCTUnwrap(image.colorSpace)
        bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try draw { $0.draw(image, in: CGRect(origin: .zero, size: CGSize(width: image.width, height: image.height))) }
    }

    /// Core Graphics counts from the bottom.
    mutating func draw(_ body: (CGContext) -> Void) throws {
        let width = width, height = height, space = space
        try bytes.withUnsafeMutableBytes { buffer in
            body(try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: width * 4, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)))
        }
    }

    /// The mean of a small patch, as red, green and blue.
    func color(_ x: Double, _ y: Double) -> [Double] {
        let left = Int(x * Double(width)), top = Int(y * Double(height))
        var sum = [0.0, 0, 0]
        for row in top - 4..<top + 4 {
            for column in left - 4..<left + 4 {
                for part in 0..<3 { sum[part] += Double(bytes[(row * width + column) * 4 + part]) / 64 }
            }
        }
        return sum
    }

    func brightest(in rows: Range<Int>) -> UInt8 {
        stride(from: rows.lowerBound * width * 4, to: rows.upperBound * width * 4, by: 4).map { bytes[$0] }.max() ?? 0
    }
}

final class CameraRollTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var files: VideoFiles { VideoFiles(root: root) { _ in 1 << 40 } }
    private let library = FakeLibrary()

    override func setUp() async throws { try files.prepare() }

    override func tearDown() async throws {
        await library.clear()
        try? FileManager.default.removeItem(at: root)
    }

    /// XCTUnwrap can't wait for its argument.
    private func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    private func scratch() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: files.scratch.path) }

    private func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    /// Every encoded byte of a track.
    private func encoded(_ url: URL, _ type: AVMediaType) async throws -> Data {
        let asset = asset(url)
        let track = try await unwrap(asset.loadTracks(withMediaType: type).first)
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var bytes = Data()
        while let sample = output.copyNextSampleBuffer() {
            if let data = sample.dataBuffer { bytes += try data.dataBytes() }
        }
        XCTAssertEqual(reader.status, .completed)
        return bytes
    }

    private func frame(_ url: URL) async throws -> ClipFrame { try await ClipFrame(url) }

    private func seal(_ url: URL) throws -> SealedVideo {
        let video = try VideoParts.seal(file: url, in: files.staging, id: UUID())
        try files.publish(video)
        return video
    }

    /// As long as the clip, with its tracks and nothing about who made it, where or when.
    private func check(_ saved: URL, against source: URL, sound: Bool = true, _ name: String = "") async throws {
        let copy = asset(saved)
        let (length, tracks, metadata) = try await copy.load(.duration, .tracks, .metadata)
        let expected = try await asset(source).load(.duration)
        XCTAssertEqual(length.seconds, expected.seconds, accuracy: 0.034, name)
        XCTAssertEqual(Set(tracks.map(\.mediaType)), sound ? [.video, .audio] : [.video], name)
        XCTAssertEqual(tracks.count, sound ? 2 : 1, name)
        XCTAssertTrue(metadata.isEmpty, "\(name) \(metadata)")
        for track in tracks {
            let extra = try await track.load(.metadata)
            XCTAssertTrue(extra.isEmpty, "\(name) \(extra)")
        }
    }

    // MARK: Photos

    private func photo(_ size: CGSize = CGSize(width: 90, height: 180)) throws -> SealedPhoto {
        try PhotoCodec.prepare(UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) {
            UIColor.white.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        })
    }

    func testPhotoIsTheOneMirageSends() async throws {
        let photo = try photo(), roll = CameraRoll(library: library, files: files)
        let caption = try XCTUnwrap(SnapCaption(text: "Hello", y: 0.5))
        try await roll.save(photo: photo, marks: SnapMarks())
        try await roll.save(photo: photo, marks: SnapMarks(caption: caption))
        let saved = await library.photos
        XCTAssertEqual(saved.count, 2)
        for (jpeg, sent) in zip(saved, [photo, try PhotoCodec.adding(SnapMarks(caption: caption), to: photo)]) {
            let image = try PhotoCodec.render(sent)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(decoded.dataProvider?.data as Data?, image.dataProvider?.data as Data?)
        }
        XCTAssertNotEqual(saved.first, saved.last)
        XCTAssertEqual(try scratch(), [])
    }

    // A changed app could send a photo that says where it was taken, or by whom.
    func testReceivedPhotoLosesWhatItSaysAboutItsSender() async throws {
        let image = try PhotoCodec.render(photo()), bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "River"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "River"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let marked = bytes as Data, key = SymmetricKey(size: .bits256)
        XCTAssertNotNil(marked.range(of: Data("River".utf8)))
        let sealed = try XCTUnwrap(AES.GCM.seal(marked, using: key).combined)
        let received = SealedPhoto(ciphertext: sealed, digest: Data(SHA256.hash(data: sealed)), key: key.withUnsafeBytes { Data($0) })
        try await CameraRoll(library: library, files: files).save(photo: received, marks: SnapMarks())
        let jpeg = try await unwrap(library.photos.first)
        XCTAssertNil(jpeg.range(of: Data("River".utf8)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(properties[kCGImagePropertyIPTCDictionary])
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, image.width)
    }

    // MARK: Videos

    func testVideoWithoutTextIsNotEncodedAgain() async throws {
        let draft = try await TestClip.record(files), sealed = try seal(draft.url)
        let roll = CameraRoll(library: library, files: files)
        try await roll.save(draft: draft, muted: false, marks: SnapMarks())
        try await roll.save(video: sealed, marks: SnapMarks())
        let saved = await library.videos
        XCTAssertEqual(saved.count, 2)
        for copy in saved {
            try await check(copy, against: draft.url)
            for type in [AVMediaType.video, .audio] {
                let bytes = try await encoded(copy, type), original = try await encoded(draft.url, type)
                XCTAssertEqual(bytes, original, "\(type)")
            }
            let before = try await frame(draft.url), after = try await frame(copy)
            XCTAssertEqual([after.width, after.height], [1080, 1920])
            XCTAssertEqual(after.color(0.25, 0.25)[0], before.color(0.25, 0.25)[0], accuracy: 1)
        }
        // The draft can still be sent.
        XCTAssertEqual(try scratch(), [draft.url.lastPathComponent])
        XCTAssertNoThrow(try files.sealRecording(file: draft.url, id: UUID()))
    }

    func testMutedReviewIsSavedWithoutSound() async throws {
        let draft = try await TestClip.record(files)
        for caption in [nil, SnapCaption(text: "Hello", y: 0.5)] {
            try await CameraRoll(library: library, files: files).save(draft: draft, muted: true, marks: SnapMarks(caption: caption))
        }
        let saved = await library.videos
        XCTAssertEqual(saved.count, 2)
        for copy in saved { try await check(copy, against: draft.url, sound: false) }
        let tracks = try await asset(draft.url).loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
    }

    /// Text goes where the player draws it, over a picture that is otherwise what the player shows.
    func testTextIsDrawnIntoTheVideoAsThePlayerShowsIt() async throws {
        let caption = try XCTUnwrap(SnapCaption(text: "Hello", y: 0.3))
        for (angle, front) in [(90, false), (270, false), (0, false), (180, false), (90, true), (0, true)] as [(CGFloat, Bool)] {
            let name = "\(angle) \(front)"
            let draft = try await TestClip.record(files, angle: angle, front: front)
            let steps = Shared<[Double]>([])
            try await CameraRoll(library: library, files: files).save(video: try seal(draft.url), marks: SnapMarks(caption: caption)) { step in
                steps.update { $0.append(step) }
            }
            let copy = try await unwrap(library.videos.last)
            try await check(copy, against: draft.url, name)
            let sound = try await encoded(copy, .audio), original = try await encoded(draft.url, .audio)
            XCTAssertEqual(sound, original, name)

            let before = try await frame(draft.url), after = try await frame(copy)
            XCTAssertEqual([after.width, after.height], [before.width, before.height], name)
            let size = CGSize(width: after.width, height: after.height), band = CaptionLayout(caption, picture: size).band
            func compare(_ x: Double, _ y: Double, inside: Bool, accuracy: Double) {
                for (new, old) in zip(after.color(x, y), before.color(x, y)) {
                    XCTAssertEqual(new, inside ? old * 0.4 : old, accuracy: accuracy, "\(name) \(x) \(y)")
                }
            }
            for x in [0.1, 0.9] {
                for y in [0.05, 0.15, 0.6, 0.9] { compare(x, y, inside: false, accuracy: 4) }
                // Beside the text, 60% black.
                compare(x, band.midY / size.height, inside: true, accuracy: 5)
            }
            // Where the band begins and ends.
            for (y, inside) in [(band.minY - 8, false), (band.minY + 8, true), (band.maxY - 8, true), (band.maxY + 8, false)] {
                compare(0.1, y / size.height, inside: inside, accuracy: 6)
            }
            XCTAssertGreaterThan(after.brightest(in: Int(band.minY)..<Int(band.maxY)), 220, "White text")

            let video = try await unwrap(asset(copy).loadTracks(withMediaType: .video).first)
            let (formats, rate) = try await video.load(.formatDescriptions, .nominalFrameRate)
            let format = try XCTUnwrap(formats.first)
            XCTAssertEqual(format.mediaSubType, .hevc)
            for key in [kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionExtension_ColorPrimaries,
                        kCMFormatDescriptionExtension_YCbCrMatrix] {
                XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: key) as? String,
                               AVVideoTransferFunction_ITU_R_709_2)
            }
            XCTAssertEqual(rate, 30, accuracy: 0.1)
            XCTAssertEqual(steps.value, steps.value.sorted())
            XCTAssertGreaterThan(steps.value.count, 5)
            XCTAssertTrue(steps.value.allSatisfy { (0...1).contains($0) })
            draft.discard()
        }
        XCTAssertEqual(try scratch(), [])
    }

    func testReceivedVideoLosesWhatItSaysAboutItsSender() async throws {
        let draft = try await TestClip.record(files)
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            return item
        }
        let export = try XCTUnwrap(AVAssetExportSession(asset: asset(draft.url), presetName: AVAssetExportPresetPassthrough))
        export.metadata = [item(.quickTimeUserDataLocationISO6709, "+12.5000+045.2500/"), item(.commonIdentifierTitle, "River")]
        let marked = root.appending(path: "marked.mp4")
        try await export.export(to: marked, as: .mp4)
        XCTAssertNotNil(try Data(contentsOf: marked).range(of: Data("River".utf8)))
        for caption in [nil, SnapCaption(text: "Hello", y: 0.5)] {
            try await CameraRoll(library: library, files: files).save(video: try seal(marked), marks: SnapMarks(caption: caption))
            let copy = try await unwrap(library.videos.last)
            try await check(copy, against: draft.url)
            let bytes = try Data(contentsOf: copy)
            for word in ["River", "+12.5"] { XCTAssertNil(bytes.range(of: Data(word.utf8))) }
        }
    }

    func testEveryFormatCanCarryText() async throws {
        for quality in [VideoQuality.hd60, .uhd30] {
            let draft = try await TestClip.record(files, quality: quality, audio: false)
            try await CameraRoll(library: library, files: files)
                .save(draft: draft, muted: false, marks: SnapMarks(caption: try XCTUnwrap(SnapCaption(text: "Hello", y: 0.5))))
            let copy = try await unwrap(library.videos.last)
            try await check(copy, against: draft.url, sound: false, quality.rawValue)
            let video = try await unwrap(asset(copy).loadTracks(withMediaType: .video).first)
            let (rate, size) = try await video.load(.nominalFrameRate, .naturalSize)
            XCTAssertEqual(rate, Float(quality.fps), accuracy: 0.1)
            XCTAssertEqual(size, CGSize(width: quality.height, height: quality.width))
            draft.discard()
        }
    }

    func testADrawingIsInTheCopyWhereThePlayerShowsIt() async throws {
        let red: [UInt8] = [255, 59, 48]
        let drawing = try XCTUnwrap(SnapDrawing([
            .init(color: red, width: 0.06, points: [CGPoint(x: 0.1, y: 0.15), CGPoint(x: 0.4, y: 0.15)]),
            .init(color: red, width: 0.06, points: [CGPoint(x: 0.1, y: 0.8)])
        ]))
        for (angle, front) in [(90, false), (0, false), (180, false), (90, true)] as [(CGFloat, Bool)] {
            let name = "\(angle) \(front)"
            let draft = try await TestClip.record(files, angle: angle, front: front, audio: false)
            try await CameraRoll(library: library, files: files).save(draft: draft, muted: false, marks: SnapMarks(drawing: drawing))
            let copy = try await frame(try unwrap(await library.videos.last)), before = try await frame(draft.url)
            XCTAssertEqual([copy.width, copy.height], [before.width, before.height], name)
            // Places count in heights of the picture.
            let scale = Double(copy.height) / Double(copy.width)
            for place in [CGPoint(x: 0.25, y: 0.15), CGPoint(x: 0.1, y: 0.8)] {
                let color = copy.color(place.x * scale, place.y)
                XCTAssertGreaterThan(color[0], 200, name)
                XCTAssertLessThan(max(color[1], color[2]), 110, name)
            }
            for place in [CGPoint(x: 0.25, y: 0.25), CGPoint(x: 0.4, y: 0.8), CGPoint(x: 0.25, y: 0.5)] {
                for (new, old) in zip(copy.color(place.x * scale, place.y), before.color(place.x * scale, place.y)) {
                    XCTAssertEqual(new, old, accuracy: 5, "\(name) \(place)")
                }
            }
            draft.discard()
        }
    }

    // The band's place alone would not show text that is mirrored or upside down.
    func testTextInTheCopyReadsAsThePlayerDrawsIt() async throws {
        let caption = try XCTUnwrap(SnapCaption(text: "Fly to Jura", y: 0.4))
        for (angle, front) in [(90, false), (0, false), (180, false), (90, true)] as [(CGFloat, Bool)] {
            let draft = try await TestClip.record(files, angle: angle, front: front, audio: false)
            try await CameraRoll(library: library, files: files).save(draft: draft, muted: false, marks: SnapMarks(caption: caption))
            let copy = try await frame(try unwrap(await library.videos.last))
            var expected = try await frame(draft.url)
            let layout = CaptionLayout(caption, picture: expected.size), height = CGFloat(expected.height)
            try expected.draw { context in
                context.translateBy(x: 0, y: height)
                context.scaleBy(x: 1, y: -1)
                layout.draw(in: context)
            }
            // The middle of the band, compared as it is and turned over each way.
            let rows = Int(layout.band.minY.rounded(.up)) + 2..<Int(layout.band.maxY) - 2
            let columns = copy.width / 4..<copy.width * 3 / 4
            func difference(mirrored: Bool = false, upsideDown: Bool = false) -> Double {
                var sum = 0.0
                for row in rows {
                    for column in columns {
                        let y = upsideDown ? rows.upperBound - 1 - (row - rows.lowerBound) : row
                        let x = mirrored ? copy.width - 1 - column : column
                        sum += abs(Double(copy.bytes[(row * copy.width + column) * 4 + 1])
                            - Double(expected.bytes[(y * copy.width + x) * 4 + 1]))
                    }
                }
                return sum / Double(rows.count * columns.count)
            }
            let right = difference(), name = "\(angle) \(front)"
            XCTAssertLessThan(right, 4, name)
            for wrong in [difference(mirrored: true), difference(upsideDown: true), difference(mirrored: true, upsideDown: true)] {
                XCTAssertGreaterThan(wrong, right * 3, name)
            }
            draft.discard()
        }
    }

    func testSoundStaysInTimeWithThePicture() async throws {
        let draft = try await TestClip.record(files)
        func start(_ url: URL) async throws -> [Double] {
            let asset = asset(url)
            let track = try await unwrap(asset.loadTracks(withMediaType: .audio).first)
            let range = try await track.load(.timeRange)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            return [range.start.seconds, range.end.seconds, try XCTUnwrap(output.copyNextSampleBuffer()).presentationTimeStamp.seconds]
        }
        let original = try await start(draft.url)
        for caption in [nil, SnapCaption(text: "Hello", y: 0.5)] {
            try await CameraRoll(library: library, files: files).save(draft: draft, muted: false, marks: SnapMarks(caption: caption))
            let copy = try await start(try unwrap(await library.videos.last))
            for (new, old) in zip(copy, original) { XCTAssertEqual(new, old, accuracy: 0.002) }
        }
    }

    // MARK: Endings

    private struct Told: Sendable {
        let notice = UUID()
        let prepared = Shared(0), outcome = Shared<[Bool]>([])

        var record: SaveRecord {
            SaveRecord { [prepared, notice] in
                prepared.update { $0 += 1 }
                return notice
            } finish: { [outcome, notice] id, saved in
                XCTAssertEqual(id, notice)
                outcome.update { $0.append(saved) }
            }
        }
    }

    func testTheOutcomeIsToldOnceAndOnlyAfterTheCopyIsReady() async throws {
        let draft = try await TestClip.record(files), video = try seal(draft.url), photo = try photo()
        for fails in [false, true] {
            await library.fail(fails ? CocoaError(.fileWriteUnknown) : nil)
            for isVideo in [false, true] {
                let told = Told()
                await library.whileAdding {
                    XCTAssertEqual(told.prepared.value, 1)
                    XCTAssertEqual(told.outcome.value, [])
                }
                let roll = CameraRoll(library: library, files: files, record: told.record)
                do {
                    if isVideo { try await roll.save(video: video, marks: SnapMarks()) } else { try await roll.save(photo: photo, marks: SnapMarks()) }
                    XCTAssertFalse(fails)
                } catch { XCTAssertTrue(fails, "\(error)") }
                XCTAssertEqual(told.outcome.value, [!fails])
                XCTAssertEqual(try scratch(), [draft.url.lastPathComponent])
            }
        }
        let added = await library.added
        XCTAssertEqual(added, 2)
        // The notice could not be stored, so nobody could be told.
        await library.fail(nil)
        await library.whileAdding(nil)
        let refused = CameraRoll(library: library, files: files, record: SaveRecord { throw SaveNotice.Failure.unavailable }
            finish: { _, _ in XCTFail("Nothing was prepared") })
        do { try await refused.save(video: video, marks: SnapMarks()); XCTFail("Refused") } catch SaveNotice.Failure.unavailable {}
        let attempts = await library.attempts
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(try scratch(), [draft.url.lastPathComponent])
    }

    func testCancelledOrForbiddenExportAddsNothing() async throws {
        let draft = try await TestClip.record(files), video = try seal(draft.url)
        for caption in [nil, SnapCaption(text: "Hello", y: 0.5)] {
            for cancels in [true, false] {
                let told = Told(), allowed = Shared(true), job = Shared<Task<Void, Error>?>(nil)
                let roll = CameraRoll(library: library, files: files, allowed: { allowed.value }, record: told.record)
                let task = Task {
                    while job.value == nil { await Task.yield() }
                    try await roll.save(video: video, marks: SnapMarks(caption: caption)) { step in
                        guard step > 0.5 else { return }
                        if cancels { job.value?.cancel() } else { allowed.value = false }
                    }
                }
                job.value = task
                do { try await task.value; XCTFail("Stopped") }
                catch { XCTAssertEqual(error is CancellationError, cancels, "\(error)") }
                XCTAssertEqual(told.prepared.value, 0)
                XCTAssertEqual(try scratch(), [draft.url.lastPathComponent])
            }
        }
        let attempts = await library.attempts
        XCTAssertEqual(attempts, 0)
    }

    // Photos has it by then, so the answer has to be the true one, and the file has to stay until it comes.
    func testCancellingWhilePhotosSavesStillTellsTheTruth() async throws {
        let draft = try await TestClip.record(files), video = try seal(draft.url)
        let told = Told(), job = Shared<Task<Void, Error>?>(nil)
        let roll = CameraRoll(library: library, files: files, record: told.record)
        await library.whileAdding { job.value?.cancel() }
        let task = Task {
            while job.value == nil { await Task.yield() }
            try await roll.save(video: video, marks: SnapMarks())
        }
        job.value = task
        try await task.value
        XCTAssertEqual(told.outcome.value, [true])
        let added = await library.added
        XCTAssertEqual(added, 1)
        XCTAssertEqual(try scratch(), [draft.url.lastPathComponent])
    }

    func testLowSpaceFailsBeforeAnythingIsDecrypted() async throws {
        let draft = try await TestClip.record(files), video = try seal(draft.url), photo = try photo()
        // Reading a part would fail differently.
        try FileManager.default.removeItem(at: files.committed.appending(path: video.assetID.uuidString))
        let bytes = try video.manifest.validate(), told = Told()
        let low = CameraRoll(library: library, files: VideoFiles(root: root) { _ in Int64(bytes) }, record: told.record)
        for kind in 0..<3 {
            do {
                switch kind {
                case 0: try await low.save(video: video, marks: SnapMarks())
                case 1: try await low.save(draft: draft, muted: false, marks: SnapMarks())
                default:
                    try await CameraRoll(library: library, files: VideoFiles(root: root) { _ in 1_000 }, record: told.record)
                        .save(photo: photo, marks: SnapMarks())
                }
                XCTFail("Full")
            } catch CocoaError.fileWriteOutOfSpace {}
            XCTAssertEqual(try scratch(), [draft.url.lastPathComponent])
        }
        XCTAssertEqual(told.prepared.value, 0)
        let attempts = await library.attempts
        XCTAssertEqual(attempts, 0)
    }

    /// Text can make the copy much larger than what was received.
    func testSpaceForTextIsCheckedBeforeDecrypting() async throws {
        let draft = try await TestClip.record(files), video = try seal(draft.url)
        draft.discard()
        // Reading a part would fail differently.
        try FileManager.default.removeItem(at: files.committed.appending(path: video.assetID.uuidString))
        let metadata = VideoMetadata(quality: .hd30, durationMS: 60_000, hasAudio: true)
        let roll = CameraRoll(library: library, files: VideoFiles(root: root) { _ in 50_000_000 })
        for caption in [nil, SnapCaption(text: "Hello", y: 0.5)] {
            do {
                try await roll.save(video: video, metadata: metadata, marks: SnapMarks(caption: caption))
                XCTFail("There are no parts")
            } catch { XCTAssertEqual(CameraRoll.isOutOfSpace(error), caption != nil, "\(error)") }
        }
        XCTAssertEqual(try scratch(), [])
    }

    func testAFullPhoneIsRecognizedHoweverItIsReported() {
        let full: [any Error] = [
            CocoaError(.fileWriteOutOfSpace), AVError(.diskFull), PHPhotosError(.notEnoughSpace), POSIXError(.ENOSPC),
            NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -34)])
        ]
        for error in full { XCTAssertTrue(CameraRoll.isOutOfSpace(error), "\(error)") }
        for error in [CocoaError(.fileReadNoPermission), AVError(.unknown), CancellationError()] as [any Error] {
            XCTAssertFalse(CameraRoll.isOutOfSpace(error), "\(error)")
        }
    }

    /// Clear media stays out of backups while it exists, and a new launch removes what a crash left.
    func testClearFilesStayOutOfBackupsAndAreRemovedAtLaunch() async throws {
        let draft = try await TestClip.record(files), video = try seal(draft.url)
        draft.discard()
        let seen = Shared<[String: Bool]>([:]), folder = files.scratch
        for caption in [nil, SnapCaption(text: "Hello", y: 0.5)] {
            try await CameraRoll(library: library, files: files).save(video: video, marks: SnapMarks(caption: caption)) { _ in
                for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".mp4") {
                    let values = try? folder.appending(path: name).resourceValues(forKeys: [.isExcludedFromBackupKey])
                    seen.update { $0[name] = values?.isExcludedFromBackup == true }
                }
            }
        }
        XCTAssertGreaterThanOrEqual(seen.value.count, 4, "A clear source and a copy each time")
        XCTAssertTrue(seen.value.values.allSatisfy { $0 })
        XCTAssertEqual(try scratch(), [])
        try Data([1]).write(to: folder.appending(path: UUID().uuidString + ".mp4"))
        try files.prepare(sweeping: true)
        XCTAssertEqual(try scratch(), [])
    }

    func testPhotosAccessIsExplained() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String,
                       "Mirage saves the photos and videos you choose to your camera roll.")
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryUsageDescription"), "It never reads the library")
    }
}
