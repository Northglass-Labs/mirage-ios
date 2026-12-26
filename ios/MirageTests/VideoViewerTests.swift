@preconcurrency import AVFoundation
import SwiftUI
import Synchronization
import UIKit
import XCTest
@testable import Mirage

@MainActor
final class VideoViewerTests: XCTestCase {
    private let namespace = UUID()
    private let author = GroupMember(card: Card(id: UUID(), identityKey: Data(repeating: 1, count: 33)), period: UUID())
    private let owner = GroupMember(card: Card(id: UUID(), identityKey: Data(repeating: 2, count: 33)), period: UUID())
    private var now = Date(timeIntervalSince1970: 1_100)

    override func tearDown() async throws {
        DeviceKey(account: namespace.uuidString).rollbackCreation()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: namespace.uuidString))
    }

    // Encode actual HEVC SDR frames with the production writer, once per fixture.
    private nonisolated static func movie(_ files: VideoFiles, audio: Bool = false,
                                         angle: CGFloat = 90) async throws -> VideoDraft {
        let writer = try VideoRecorder(files: files, quality: .hd60, audio: audio, angle: angle, front: false)
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           options, &pixel), kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                    formatDescriptionOut: &format), noErr)
        for i in 0..<12 {
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                            presentationTimeStamp: CMTime(value: Int64(i), timescale: 60),
                                            decodeTimeStamp: .invalid)
            try writer.appendVideo(CMSampleBuffer(imageBuffer: image, formatDescription: XCTUnwrap(format),
                                                    sampleTiming: timing))
            if audio { try writer.appendAudio(silence(at: timing.presentationTimeStamp)) }
            try await Task.sleep(for: .milliseconds(17))
        }
        return try await writer.finish()
    }

    private nonisolated static func silence(at start: CMTime) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                 channels: 1, interleaved: true))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        pcm.frameLength = 800
        memset(try XCTUnwrap(pcm.int16ChannelData)[0], 0, 1600)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: start, decodeTimeStamp: .invalid)
        var size = 2
        XCTAssertEqual(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                            makeDataReadyCallback: nil, refcon: nil,
                                            formatDescription: format.formatDescription, sampleCount: 800,
                                            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                            sampleBufferOut: &sample), noErr)
        let buffer = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
                                                                     blockBufferMemoryAllocator: nil, flags: 0,
                                                                     bufferList: pcm.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(buffer), noErr)
        return buffer
    }

    private func seed(_ vault: Vault, _ retention: Retention, _ playback: VideoPlayback = .once,
                      group: Bool = false, clip: VideoDraft? = nil, durationMS: Int = 200,
                      bytes: Data = Data(repeating: 1, count: 1024), openToken: UUID? = nil, issuedAt: Int64 = 1_000_000,
                      caption: SnapCaption? = nil) async throws -> UUID {
        let files = try vault.videoFiles
        let video: SealedVideo
        if let clip {
            video = try files.sealRecording(file: clip.url, id: UUID())
        } else {
            let draft = try files.newRecording(reserving: bytes.count)
            try bytes.write(to: draft)
            video = try files.sealRecording(file: draft, id: UUID())
            try FileManager.default.removeItem(at: draft)
        }
        let sender = author, me = owner, message = UUID()
        // Deliberate collision between group and direct thread IDs.
        let context = group ? GroupMessageContext(groupID: sender.id, revision: 1, messageID: message,
                                                  sender: sender, owner: me) : nil
        let policy = ChatPolicy(duration: .fiveMinutes, revision: 1, author: sender.id)
        let descriptor = VideoDescriptor(manifest: video.manifest, key: video.key, sender: sender.card,
                                         recipient: me.card, context: context, messageID: message, deliveryID: UUID(),
                                         issuedAt: issuedAt, expiresAt: 86_400_000 + issuedAt, quality: .hd60, hasAudio: clip?.hasAudio ?? false,
                                         durationMS: durationMS, retention: retention, playback: playback,
                                         policy: retention == .saved ? policy : nil, openToken: openToken,
                                         caption: caption)
        try await vault.transaction(publishingVideo: video) { state in
            state.account = Account(card: me.card, credential: Data(), pending: [])
            if state.contacts[sender.id] == nil {
                state.contacts[sender.id] = Contact(card: sender.card, isFriend: true, localVerified: true, remoteVerified: true)
            }
            let receipt: Receipt
            if group {
                let roster = GroupAudience(id: sender.id, revision: 1, members: [sender, me], policy: policy)
                state.groups[sender.id] = GroupState(title: "Group", creator: sender.id, roster: roster)
                receipt = .group(id: sender.id, sender: GroupParticipant(sender), message: message)
            } else {
                receipt = .message(sender: sender.id, id: message)
            }
            state.receipts[.delivery(sender: sender.id, id: descriptor.deliveryID)] = descriptor.expiresAt
            state.acceptVideo(descriptor, message: receipt, id: video.assetID, deadline: 87_280_000)
        }
        return video.assetID
    }

    private func bind(_ viewer: Viewer, _ vault: Vault, group: Bool = false) async throws {
        let thread = group ? ConversationID.group(author.id) : .direct(author.id)
        let verified = try await vault.inspect { state, vault in VerifiedThread(for: thread, state: state, vault: vault) }
        viewer.update(try XCTUnwrap(verified), deadline: nil)
    }

    private func viewer(_ vault: Vault, group: Bool = false,
                        read: @escaping VideoResourceLoader.Read = VideoParts.read) async throws -> Viewer {
        let viewer = Viewer(vault: vault, wall: { self.now }, monotonic: { .now }, readVideo: read)
        try await bind(viewer, vault, group: group)
        return viewer
    }

    private func contents(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    /// Clear files, and the parts of videos that are being viewed.
    private func leftovers(_ vault: Vault) throws -> [String] {
        let files = try vault.videoFiles
        return try contents(files.scratch) + contents(files.viewing)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    func testReceivedVideoIsFramedAsItWasHeldBeforeItAppears() async throws {
        let vault = try Vault(namespace: namespace)
        for (angle, gravity) in [(90, .resizeAspectFill), (270, .resizeAspectFill),
                                 (0, .resizeAspect), (180, .resizeAspect)] as [(CGFloat, AVLayerVideoGravity)] {
            let clip = try await Self.movie(vault.videoFiles, angle: angle)
            defer { clip.discard() }
            let id = try await seed(vault, .replay, .loop, clip: clip)
            let viewer = try await viewer(vault)
            defer { viewer.leaveConversation() }
            try await viewer.openVideo(id, now: now)
            for replay in [false, true] {
                if replay {
                    viewer.dismiss()
                    try viewer.replayVideo()
                }
                let player = try XCTUnwrap(viewer.video)
                // Nothing can be drawn until the layer has a player.
                let attached = Mutex<[AVLayerVideoGravity]>([])
                let watch = player.layer.observe(\.player) { layer, _ in
                    if layer.player != nil { attached.withLock { $0.append(layer.videoGravity) } }
                }
                await player.play()
                XCTAssertEqual(attached.withLock { $0 }, [gravity], "\(angle)")
                watch.invalidate()
            }
        }
    }

    func testTextFollowsTheVideoAndItsReplayAndLetsATapThrough() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let caption = try XCTUnwrap(SnapCaption(text: "Hello", y: 0.25))
        let id = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS, caption: caption)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.badURL) }
        let session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.now })
        session.page = .chats
        session.active = true
        await session.refresh()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SnapView().environment(session))
        window.isHidden = false
        defer { window.isHidden = true }
        let thread = ConversationID.direct(author.id)
        session.openSnaps(in: thread)
        try await waitFor { session.viewer.video?.picture != nil }
        let player = try XCTUnwrap(session.viewer.video)
        XCTAssertEqual(player.marks.caption, caption)
        XCTAssertEqual(session.viewer.marks.caption, session.viewer.isWaitingForFrame ? nil : caption)
        try await waitFor { !session.viewer.isWaitingForFrame }
        XCTAssertEqual(session.viewer.marks.caption, caption)
        XCTAssertEqual(player.picture, CGSize(width: 1080, height: 1920))
        // Past the time in which a second tap is ignored.
        try await Task.sleep(for: session.viewer.tapDelay + .milliseconds(100))
        let size = window.bounds.size
        let onText = window.hitTest(CGPoint(x: size.width / 2, y: size.height / 4), with: nil)
        XCTAssertNotNil(onText)
        XCTAssertTrue(onText === window.hitTest(CGPoint(x: size.width / 2, y: size.height * 0.6), with: nil),
                      "The text is not in the way of a tap")
        session.viewer.tap()
        try await waitFor { !session.showsSnaps }
        session.path = [.conversation(thread)]
        await session.refresh()
        try session.viewer.replayVideo(id)
        XCTAssertEqual(session.viewer.video?.marks.caption, caption)
        session.viewer.dismiss()
    }

    func testVideoReceiptRequiresAVisibleFirstFrameEvenForALoop() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        defer { clip.discard() }
        let id = try await seed(vault, .replay, .loop, group: true, clip: clip, openToken: UUID())
        let viewer = try await viewer(vault, group: true)
        defer { viewer.leaveConversation() }
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        try await waitFor { player.layer.player?.timeControlStatus == .playing }
        let prepared = try await vault.inspect { state, _ in state.history[id] }
        XCTAssertEqual(prepared?.seenAt, now)
        XCTAssertNotEqual(prepared?.openNotified, true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: VideoSurface(video: player))
        window.rootViewController?.view.isHidden = true
        window.isHidden = false
        defer { window.isHidden = true }
        try await waitFor { player.layer.isReadyForDisplay }
        try await Task.sleep(for: .milliseconds(100))
        let hidden = try await vault.inspect { state, _ in state.history[id] }
        XCTAssertNotEqual(hidden?.openNotified, true)
        window.rootViewController?.view.isHidden = false
        try await vault.waitForOpenReceipt(id)
    }

    func testVideoReceiptSkipsFailedPlaybackAndReplayAfterCancelledOpening() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        defer { clip.discard() }
        let invalid = try await seed(vault, .replay, clip: clip, durationMS: 1_000, openToken: UUID())
        let cancelled = try await seed(vault, .replay, .loop, clip: clip, openToken: UUID())
        let valid = try await seed(vault, .saved, .loop, clip: clip, openToken: UUID())
        let viewer = try await viewer(vault)
        defer { viewer.leaveConversation() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        func show(_ player: VideoPlayer) async {
            window.rootViewController = UIHostingController(rootView: VideoSurface(video: player))
            window.isHidden = false
            await player.play()
        }
        try await viewer.openVideo(invalid, now: now)
        await show(try XCTUnwrap(viewer.video))
        XCTAssertFalse(viewer.isPresenting)
        try await viewer.openVideo(cancelled, now: now)
        viewer.dismiss()
        try viewer.replayVideo()
        let replay = try XCTUnwrap(viewer.video)
        await show(replay)
        try await waitFor { replay.layer.isReadyForDisplay && (replay.layer.player?.currentTime().seconds ?? 0) > 0.05 }
        viewer.dismiss()
        try await viewer.openVideo(valid, now: now)
        await show(try XCTUnwrap(viewer.video))
        try await vault.waitForOpenReceipt(valid)
        let notified = try await vault.inspect { state, _ in state.history.values.filter { $0.openNotified == true } }
        XCTAssertEqual(notified.map(\.id), [valid])
    }

    func testIncomingLinkWaitsForVideoPresentationAndReplay() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.badURL) }
        let session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.now })
        try await vault.transaction { try $0.setUsername("Avery", now: 1) } // A link waits until there is one.
        let thread = Screen.conversation(author.id)
        session.path = [thread]
        session.active = true
        await session.refresh()
        let viewer = session.viewer
        try await viewer.openVideo(id, now: now)
        session.openFriendLink(relay.base)
        XCTAssertNil(session.readyFriendLinkID)
        viewer.dismiss()
        XCTAssertEqual(viewer.replayID, id)
        XCTAssertNil(session.readyFriendLinkID)
        try viewer.replayVideo()
        XCTAssertNil(session.readyFriendLinkID)
        viewer.dismiss()
        XCTAssertNotNil(session.readyFriendLinkID)
        await session.reviewFriendLink()
        XCTAssertEqual(session.path, [thread, .reviewLink])
    }

    func testLockDuringRangeRead() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay)
        let pending = Mutex(false), resume = DispatchSemaphore(value: 0)
        let viewer = try await viewer(vault) { range, sealed, root in
            let bytes = try VideoParts.read(range, from: sealed, in: root)
            pending.withLock { $0 = true }
            _ = resume.wait(timeout: .now() + 6)
            return bytes
        }
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video)
        var callbacks = 0
        let response = Task {
            try await player.loader.respond(to: 0..<8) { _ in callbacks += 1 }
        }
        try await waitFor { pending.withLock { $0 } }
        let state = try await vault.inspect { state, _ in state }
        XCTAssertNil(state.videos[id])
        XCTAssertNil(state.videoAssets[id])
        XCTAssertEqual(state.history[id]?.seenAt, now)
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertFalse(viewer.isPresenting)
        XCTAssertNil(viewer.replayID)
        resume.signal()
        if case .success = await response.result { XCTFail("Cancelled load returned bytes") }
        XCTAssertEqual(callbacks, 0)
        XCTAssertNil(player.layer.player)
        XCTAssertEqual(try leftovers(vault), [])
    }

    func testFailedSpendLeavesNoVolatileGrantOrTemporaryLinks() async throws {
        let failing = Mutex(false)
        let vault = try Vault(namespace: namespace, beforeCommit: {
            if failing.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let id = try await seed(vault, .replay)
        let viewer = try await viewer(vault)
        failing.withLock { $0 = true }
        do {
            try await viewer.openVideo(id, now: now)
            XCTFail("A failed spend cannot grant playback")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertFalse(viewer.isPresenting)
        XCTAssertNil(viewer.replayID)
        XCTAssertEqual(try leftovers(vault), [])
        let state = try await vault.inspect { state, _ in state }
        XCTAssertNotNil(state.videos[id])
        XCTAssertEqual(state.history[id]?.isUnread, true)
        failing.withLock { $0 = false }
        try await viewer.openVideo(id, now: now)
        viewer.leaveConversation()
    }

    func testBoundedCacheAndCancellationOnDismiss() async throws {
        let vault = try Vault(namespace: namespace)
        let stride = 4 * 1024 * 1024 - 28
        let bytes = Data(repeating: 1, count: stride) + Data(repeating: 2, count: stride) + Data([3])
        let id = try await seed(vault, .replay, bytes: bytes)
        let reads = Mutex<[Int64]>([])
        let viewer = try await viewer(vault) { range, sealed, root in
            reads.withLock { $0.append(range.lowerBound) }
            return try VideoParts.read(range, from: sealed, in: root)
        }
        try await viewer.openVideo(id, now: now)
        let loader = try XCTUnwrap(viewer.video?.loader)
        let boundary = Int64(stride)
        var returned = Data()
        try await loader.respond(to: (boundary - 1)..<(boundary + 1)) { returned.append($0) }
        try await loader.respond(to: 0..<1) { returned.append($0) }
        try await loader.respond(to: (2 * boundary)..<(2 * boundary + 1)) { returned.append($0) }
        try await loader.respond(to: boundary..<(boundary + 1)) { returned.append($0) }
        XCTAssertEqual(returned, Data([1, 2, 1, 3, 2]))
        XCTAssertEqual(reads.withLock { $0 }, [0, boundary, 2 * boundary, boundary])
        var sizes: [Int] = []
        do {
            try await loader.respond(to: 0..<boundary) { data in
                sizes.append(data.count)
                viewer.dismiss()
            }
            XCTFail("A dismissed player cannot finish the request")
        } catch is CancellationError {}
        XCTAssertEqual(sizes.count, 1)
        XCTAssertLessThan(try XCTUnwrap(sizes.first), stride)
    }

    func testPlaybackAndRetentionInBothThreads() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        for group in [false, true] {
            for retention in Retention.allCases {
                for playback in VideoPlayback.allCases {
                    let id = try await seed(vault, retention, playback, group: group, clip: clip)
                    let viewer = try await viewer(vault, group: group)
                    try await viewer.openVideo(id, now: now)
                    XCTAssertTrue(viewer.isPresenting)
                    XCTAssertNil(viewer.replayID)
                    let player = try XCTUnwrap(viewer.video)
                    await player.play()
                    let av = try XCTUnwrap(player.layer.player)
                    XCTAssertFalse(av.allowsExternalPlayback)
                    let asset = try XCTUnwrap(av.currentItem?.asset as? AVURLAsset)
                    XCTAssertEqual(asset.referenceRestrictions, .forbidAll)
                    XCTAssertFalse(asset.url.isFileURL)
                    XCTAssertEqual(asset.url.scheme, "mirage-video")
                    if playback == .once {
                        try await waitFor { !viewer.isPresenting }
                    } else {
                        let ends = Mutex(0)
                        let token = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                                         object: av.currentItem, queue: .main) { _ in
                            ends.withLock { $0 += 1 }
                        }
                        defer { NotificationCenter.default.removeObserver(token) }
                        try await waitFor { ends.withLock { $0 >= 2 } }
                        XCTAssertTrue(viewer.isPresenting)
                        viewer.dismiss()
                    }
                    XCTAssertNil(player.layer.player)
                    XCTAssertNil(av.currentItem)
                    XCTAssertTrue(av.isMuted)
                    let state = try await vault.inspect { state, _ in state }
                    XCTAssertEqual(state.history[id]?.seenAt, now)
                    XCTAssertEqual(state.videos[id] != nil, retention == .saved)
                    XCTAssertEqual(viewer.replayID, retention == .replay ? id : nil)
                    if retention == .replay {
                        try viewer.replayVideo()
                        let replay = try XCTUnwrap(viewer.video)
                        await replay.play()
                        XCTAssertNotNil(replay.layer.player)
                        viewer.dismiss()
                    }
                    XCTAssertThrowsError(try viewer.replayVideo())
                    if retention == .saved {
                        try await viewer.openVideo(id, now: now)
                        try await viewer.deleteSaved(id)
                        XCTAssertFalse(viewer.isPresenting)
                    } else {
                        let repeatOpen: Void? = try? await viewer.openVideo(id, now: now)
                        XCTAssertNil(repeatOpen)
                    }
                    viewer.leaveConversation()
                }
            }
        }
        clip.discard()
        XCTAssertEqual(try leftovers(vault), [])
    }

    /// With an App Group, the store and the clear files are in two containers. iOS may refuse a hard link from one into
    /// the other, so the parts of a video that is being viewed stay in the store.
    func testALimitedVideoOpensWhenClearFilesAreKeptElsewhere() async throws {
        let location = StoreLocation(directory: StoreLocation.namespace(namespace).directory, keychainGroup: "group.example")
        // The simulator has no such group, so the key is the app's own.
        let key = DeviceKey(account: namespace.uuidString)
        let vault = try Vault(location: location, deviceKey: key, moving: nil), files = try vault.videoFiles
        defer { try? FileManager.default.removeItem(at: files.scratch) }
        XCTAssertFalse(files.scratch.path.hasPrefix(location.directory.path))
        let clip = try await Self.movie(files), recording = clip.url.lastPathComponent
        XCTAssertEqual(try contents(files.scratch), [recording])
        let ids = [try await seed(vault, .replay, clip: clip), try await seed(vault, .replay, clip: clip)]
        let viewer = try await viewer(vault)
        for id in ids {
            try await viewer.openVideo(id, now: now)
            let player = try XCTUnwrap(viewer.video)
            await player.play()
            XCTAssertNotNil(player.layer.player)
            XCTAssertEqual(try contents(files.scratch), [recording], "Only clear files")
            XCTAssertTrue(try contents(files.viewing).contains(id.uuidString))
            XCTAssertFalse(try contents(files.committed).contains(id.uuidString))
            viewer.dismiss()
        }
        try viewer.replayVideo(ids[0])
        let replay = try XCTUnwrap(viewer.video)
        await replay.play()
        XCTAssertNotNil(replay.layer.player)
        viewer.dismiss()
        XCTAssertEqual(try contents(files.viewing), [ids[1].uuidString], "Its replay is unused")
        // As after a crash.
        _ = try Vault(location: location, deviceKey: key, moving: nil)
        XCTAssertEqual(try leftovers(vault), [])
        XCTAssertEqual(try contents(files.root).sorted(), ["committed", "staging", "viewing"])
    }

    // What you have sent or seen shows its first frame in the chat. Nothing else may.
    func testASavedVideoShowsItsFirstFrameOnceItWasOpened() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        for group in [false, true] {
            let thread = group ? ConversationID.group(author.id) : .direct(author.id)
            let saved = try await seed(vault, .saved, group: group, clip: clip)
            let limited = try await seed(vault, .replay, group: group, clip: clip)
            let viewer = try await viewer(vault, group: group)
            for id in [saved, limited] {
                let early = try? await viewer.frame(of: id, in: thread)
                XCTAssertNil(early, "It still waits to be opened")
            }
            try await viewer.openVideo(saved, now: now)
            viewer.dismiss()
            let before = try leftovers(vault)
            let frame = try await viewer.frame(of: saved, in: thread)
            XCTAssertGreaterThan(frame.height, frame.width, "Upright, as it was held")
            XCTAssertLessThanOrEqual(frame.height, 768)
            let state = try await vault.inspect { state, _ in state }
            XCTAssertNotNil(state.videos[saved], "Looking doesn't use it up")
            let other = try? await viewer.frame(of: saved, in: group ? .direct(author.id) : .group(author.id))
            XCTAssertNil(other)
            XCTAssertEqual(try leftovers(vault), before, "Never written out")
            now += 301
            let expired = try? await viewer.frame(of: saved, in: thread)
            XCTAssertNil(expired)
            now -= 301
        }
    }

    func testAFirstFrameOutlivesTheDeletionOfAnotherVideoOnly() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles), thread = ConversationID.direct(author.id)
        let kept = try await seed(vault, .saved, clip: clip), other = try await seed(vault, .saved, clip: clip)
        let holding = Mutex(false), reading = Mutex(false), resume = DispatchSemaphore(value: 0)
        let viewer = try await viewer(vault) { range, sealed, root in
            let bytes = try VideoParts.read(range, from: sealed, in: root)
            if holding.withLock({ held in defer { held = false }; return held }) {
                reading.withLock { $0 = true }
                _ = resume.wait(timeout: .now() + 6)
            }
            return bytes
        }
        for id in [kept, other] {
            try await viewer.openVideo(id, now: now)
            viewer.dismiss()
        }
        for deleted in [other, kept] {
            holding.withLock { $0 = true }
            reading.withLock { $0 = false }
            let loading = Task { try? await viewer.frame(of: kept, in: thread) }
            try await waitFor { reading.withLock { $0 } }
            try await viewer.deleteItem(deleted, in: thread)
            resume.signal()
            let frame = await loading.value
            XCTAssertEqual(frame != nil, deleted == other)
        }
    }

    func testSavedTimerStopsLoopBeyondDeliveryDeadline() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let id = try await seed(vault, .saved, .loop, group: true, clip: clip)
        now += 90_000
        let viewer = try await viewer(vault, group: true)
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        let av = try XCTUnwrap(player.layer.player)
        now += 299
        try await viewer.sweep()
        XCTAssertTrue(viewer.isPresenting)
        now += 1
        try await viewer.sweep()
        XCTAssertFalse(viewer.isPresenting)
        XCTAssertNil(av.currentItem)
        let state = try await vault.inspect { state, _ in state }
        XCTAssertNil(state.history[id])
        XCTAssertNil(state.videos[id])
        XCTAssertNil(state.videoAssets[id])
    }

    func testAudioInterruptionStopsLoopAndDropsReplay() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles, audio: true)
        let id = try await seed(vault, .replay, .loop, clip: clip)
        let viewer = try await viewer(vault)
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        let av = try XCTUnwrap(player.layer.player)
        try await waitFor { av.timeControlStatus == .playing }
        XCTAssertFalse(av.isMuted)
        XCTAssertEqual(av.audiovisualBackgroundPlaybackPolicy, .pauses)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance())
        XCTAssertNil(viewer.replayID)
        XCTAssertFalse(viewer.isPresenting)
        XCTAssertTrue(av.isMuted)
        XCTAssertNil(av.currentItem)
        XCTAssertNil(player.layer.player)
        XCTAssertThrowsError(try viewer.replayVideo())
    }

    func testRemovingAudioDeviceDoesNotRedirectPrivateSoundToSpeaker() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles, audio: true)
        let id = try await seed(vault, .replay, .loop, clip: clip)
        let viewer = try await viewer(vault)
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        let av = try XCTUnwrap(player.layer.player)
        try await waitFor { av.timeControlStatus == .playing }
        XCTAssertFalse(av.isMuted)
        // Prevent queued main-actor cleanup from hiding late audio shutdown.
        let posted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
                                            object: AVAudioSession.sharedInstance(),
                                            userInfo: [AVAudioSessionRouteChangeReasonKey:
                                                       AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            posted.signal()
        }
        XCTAssertEqual(posted.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(av.isMuted)
        XCTAssertEqual(av.rate, 0)
        XCTAssertFalse(viewer.isPresenting)
        try await waitFor { av.currentItem == nil }
        XCTAssertNil(viewer.replayID)
        XCTAssertFalse(viewer.isPresenting)
    }

    func testReleasingViewerRetiresRetainedLayer() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let id = try await seed(vault, .replay, .loop, clip: clip)
        var owner: Viewer? = try await viewer(vault)
        try await owner?.openVideo(id, now: now)
        let player = try XCTUnwrap(owner?.video)
        await player.play()
        let av = try XCTUnwrap(player.layer.player)
        owner = nil
        XCTAssertTrue(av.isMuted)
        XCTAssertNil(av.currentItem)
        XCTAssertNil(player.layer.player)
    }

    func testRelaunchAndDuplicateDeliveryCannotRestoreSpentVideo() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay)
        let saved = try await seed(vault, .saved)
        let viewer = try await viewer(vault)
        let copy = try await vault.inspect { state, _ in try XCTUnwrap(state.videos[id]) }
        try await viewer.openVideo(id, now: now)
        viewer.dismiss()
        XCTAssertEqual(viewer.replayID, id)
        let reopened = try Vault(namespace: namespace)
        let next = try await self.viewer(reopened)
        XCTAssertNil(next.replayID)
        let envelope = Envelope(deliveryID: copy.deliveryID.relayID, recipient: copy.recipient.id.relayID,
                                expiresAt: copy.expiresAt, kind: 1, packet: Data(), attachmentID: copy.manifest.attachmentID.relayID,
                                ciphertext: nil, sender: copy.sender.id.relayID, videoManifest: copy.manifest)
        let state = try await reopened.transaction { state in
            _ = try state.queueDownload(envelope, from: copy.sender.id, deliveryID: copy.deliveryID, owner: copy.recipient,
                                        manifest: copy.manifest, now: 1_100_000, ready: [])
            return state
        }
        XCTAssertTrue(state.videoInbox.isEmpty)
        XCTAssertNil(state.videos[id])
        XCTAssertEqual(state.receipts[.message(sender: copy.sender.id, id: copy.messageID)], 87_400_000)
        XCTAssertEqual(state.history[id]?.isUnread, false)
        let spent: Void? = try? await next.openVideo(id, now: now)
        XCTAssertNil(spent)
        try await next.openVideo(saved, now: now)
        next.dismiss()
        XCTAssertEqual(try leftovers(vault), [])
    }

    func testThreadChangeInterruptionAndSingleReplay() async throws {
        let vault = try Vault(namespace: namespace)
        let first = try await seed(vault, .replay)
        let second = try await seed(vault, .replay)
        let third = try await seed(vault, .replay, group: true)
        let viewer = try await viewer(vault)
        try await viewer.openVideo(first, now: now)
        viewer.dismiss()
        try await viewer.openVideo(second, now: now)
        viewer.dismiss()
        XCTAssertEqual(viewer.replayIDs, [first, second])
        try viewer.replayVideo(first)
        viewer.dismiss()
        XCTAssertThrowsError(try viewer.replayVideo(first))
        XCTAssertEqual(viewer.replayIDs, [second])
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance())
        XCTAssertNil(viewer.replayID)
        try await bind(viewer, vault, group: true)
        try await viewer.openVideo(third, now: now)
        try await bind(viewer, vault)
        XCTAssertFalse(viewer.isPresenting)
        XCTAssertNil(viewer.replayID)
        XCTAssertThrowsError(try viewer.replayVideo())
    }

    func testAnUnusedReplayOfAVideoOutlastsAGlanceAway() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay)
        let session = try await chats(vault), viewer = session.viewer
        session.path = [.conversation(author.id)]
        await session.refresh()
        try await viewer.openVideo(id, now: now)
        viewer.dismiss()
        for leaves in [false, true] {
            session.setActive(false)
            XCTAssertThrowsError(try viewer.replayVideo(id), "Nothing opens without the focus")
            if leaves { session.leave() }
            session.active = true // Without a sync.
            viewer.setActive(true)
            await session.refresh()
            XCTAssertEqual(viewer.replayIDs, leaves ? [] : [id])
        }
        XCTAssertEqual(try leftovers(vault), [])
    }

    func testAVideoThatIsSpentAsTheFocusGoesCanStillBeReplayed() async throws {
        let late = Mutex<(@MainActor @Sendable () -> Void)?>(nil)
        let vault = try Vault(namespace: namespace, beforeCommit: {
            guard let change = late.withLock({ change in
                defer { change = nil }
                return change
            }) else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated(change) }
        })
        let session = try await chats(vault), viewer = session.viewer
        session.path = [.conversation(author.id)]
        for leaves in [false, true] {
            let id = try await seed(vault, .replay)
            await session.refresh()
            late.withLock {
                $0 = {
                    session.setActive(false)
                    if leaves { session.leave() }
                }
            }
            do {
                try await viewer.openVideo(id, now: now)
                XCTFail("Nothing opens without the focus")
            } catch { XCTAssertEqual(error as? Viewer.Failure, .spent) }
            session.active = true // Without a sync.
            viewer.setActive(true)
            await session.refresh()
            XCTAssertEqual(viewer.replayIDs, leaves ? [] : [id])
            if !leaves { try viewer.replayVideo(id) }
            viewer.dismiss()
            XCTAssertThrowsError(try viewer.replayVideo(id))
        }
        XCTAssertEqual(try leftovers(vault), [])
    }

    // The real surface plays them. Only a tap or the end of a video moves on.
    func testVideosOpenedFromChatsFollowEachOtherAndKeepTheirReplays() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let first = try await seed(vault, .replay, clip: clip, durationMS: clip.durationMS)
        let second = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS, issuedAt: 1_001_000)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.badURL) }
        let session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.now })
        session.page = .chats
        session.active = true
        await session.refresh()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SnapView().environment(session))
        window.isHidden = false
        defer { window.isHidden = true }
        let thread = ConversationID.direct(author.id)
        session.openSnaps(in: thread)
        try await waitFor { session.viewer.video != nil }
        let one = try XCTUnwrap(session.viewer.video)
        try await waitFor { session.viewer.video.map { $0 !== one } ?? false }
        // The second one loops until a tap.
        let two = session.viewer.video
        try await waitFor { !session.viewer.isWaitingForFrame }
        try await Task.sleep(for: session.viewer.tapDelay + .milliseconds(50))
        XCTAssertTrue(session.viewer.video === two)
        session.viewer.tap()
        try await waitFor { !session.showsSnaps }
        XCTAssertNil(session.alert)
        session.path = [.conversation(thread)]
        await session.refresh()
        XCTAssertEqual(session.viewer.replayIDs, [first, second])
        try session.viewer.replayVideo(second)
        session.viewer.dismiss()
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance())
        XCTAssertEqual(session.viewer.replayIDs, [])
        XCTAssertEqual(try contents(vault.videoFiles.viewing), [])
    }

    private func chats(_ vault: Vault) async throws -> Session {
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.badURL) }
        let session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.now })
        session.page = .chats
        session.active = true
        await session.refresh()
        return session
    }

    private func mount(_ session: Session) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SnapView().environment(session))
        window.isHidden = false
        return window
    }

    private func unopened(_ vault: Vault) async throws -> Set<UUID> {
        try await vault.inspect { state, _ in Set(state.history.values.filter(\.isUnopenedSnap).map(\.id)) }
    }

    func testAirPlaySpendsNoVideo() async throws {
        let vault = try Vault(namespace: namespace)
        let first = try await seed(vault, .replay), second = try await seed(vault, .replay)
        let session = try await chats(vault)
        session.viewer.usesAirPlay = { true }
        session.openSnaps(in: .direct(author.id))
        try await waitFor { !session.showsSnaps }
        XCTAssertNotNil(session.alert)
        var left = try await unopened(vault)
        XCTAssertEqual(left, [first, second])
        // Inside a chat, and for a replay.
        session.path = [.conversation(author.id)]
        await session.refresh()
        let refused: Void? = try? await session.viewer.openVideo(second, now: now)
        XCTAssertNil(refused)
        left = try await unopened(vault)
        XCTAssertEqual(left, [first, second])
        session.viewer.usesAirPlay = { false }
        try await session.viewer.openVideo(second, now: now)
        session.viewer.dismiss()
        session.viewer.usesAirPlay = { true }
        XCTAssertThrowsError(try session.viewer.replayVideo(second))
        XCTAssertEqual(session.viewer.replayIDs, [second])
    }

    func testAFailedVideoEndsTheSequence() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        _ = try await seed(vault, .replay, clip: clip, durationMS: 1_000)
        let second = try await seed(vault, .replay, clip: clip, durationMS: 1_000, issuedAt: 1_001_000)
        let session = try await chats(vault)
        let window = try mount(session)
        defer { window.isHidden = true }
        session.openSnaps(in: .direct(author.id))
        try await waitFor { !session.showsSnaps }
        XCTAssertNotNil(session.alert)
        try await Task.sleep(for: .milliseconds(100))
        let left = try await unopened(vault)
        XCTAssertEqual(left, [second])
    }

    func testAudioInterruptionWhileOpeningEndsTheSequence() async throws {
        let armed = Mutex(false)
        let vault = try Vault(namespace: namespace, beforeCommit: {
            if armed.withLock({ $0 }) {
                NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                                object: AVAudioSession.sharedInstance())
            }
        })
        _ = try await seed(vault, .replay)
        let second = try await seed(vault, .replay, issuedAt: 1_001_000)
        let session = try await chats(vault)
        armed.withLock { $0 = true }
        session.openSnaps(in: .direct(author.id))
        try await waitFor { !session.showsSnaps }
        armed.withLock { $0 = false }
        XCTAssertNotNil(session.alert)
        let left = try await unopened(vault)
        XCTAssertEqual(left, [second])
    }

    // Nothing plays without a mounted surface, so no frame ever appears.
    func testTapsWaitForTheFirstFrame() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let id = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS)
        let session = try await chats(vault), viewer = session.viewer
        session.path = [.conversation(author.id)]
        await session.refresh()
        for replay in [false, true] {
            if replay { try viewer.replayVideo(id) } else { try await viewer.openVideo(id, now: now) }
            XCTAssertTrue(viewer.isWaitingForFrame)
            try await Task.sleep(for: .milliseconds(400))
            viewer.tap()
            XCTAssertTrue(viewer.isPresenting, "Nobody saw it yet")
            let window = try mount(session)
            defer { window.isHidden = true }
            try await waitFor { !viewer.isWaitingForFrame }
            viewer.tap()
            XCTAssertTrue(viewer.isPresenting, "It only just appeared")
            try await Task.sleep(for: .milliseconds(350))
            viewer.tap()
            XCTAssertFalse(viewer.isPresenting)
        }
    }

    func testAVideoWithoutAFrameFails() async throws {
        let vault = try Vault(namespace: namespace)
        _ = try await seed(vault, .replay)
        let second = try await seed(vault, .replay, issuedAt: 1_001_000)
        let session = try await chats(vault)
        session.viewer.frameTimeout = .milliseconds(200)
        session.openSnaps(in: .direct(author.id))
        try await waitFor { session.viewer.isPresenting }
        try await waitFor { !session.showsSnaps }
        XCTAssertNotNil(session.alert)
        let left = try await unopened(vault)
        XCTAssertEqual(left, [second])
    }

    func testCloseLetsASpentVideoAppearFirst() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let first = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS)
        let second = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS, issuedAt: 1_001_000)
        let session = try await chats(vault), viewer = session.viewer
        for chat in [false, true] {
            if chat {
                session.path = [.conversation(author.id)]
                await session.refresh()
                session.openSnap(second, in: .direct(author.id))
            } else {
                session.openSnaps(in: .direct(author.id))
            }
            try await waitFor { viewer.isWaitingForFrame }
            XCTAssertFalse(session.closeRequested)
            session.closeSnap()
            XCTAssertTrue(viewer.isWaitingForFrame, "It is spent, so it still appears")
            XCTAssertTrue(session.closeRequested)
            viewer.tapDelay = .seconds(60)
            session.closeSnap()
            XCTAssertTrue(viewer.isWaitingForFrame, "A double press")
            let window = try mount(session)
            defer { window.isHidden = true }
            try await waitFor { viewer.isPresenting && !viewer.isWaitingForFrame }
            XCTAssertFalse(session.closeRequested)
            session.closeSnap()
            XCTAssertTrue(viewer.isPresenting, "The frame came between the two presses")
            viewer.tapDelay = .zero
            session.closeSnap()
            XCTAssertFalse(session.showsSnaps)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(session.showsSnaps)
            XCTAssertNil(session.alert)
            let left = try await unopened(vault)
            XCTAssertEqual(left, chat ? [] : [second])
            XCTAssertFalse(left.contains(first))
        }
    }

    func testASecondCloseLeavesAStuckVideo() async throws {
        let vault = try Vault(namespace: namespace)
        for second in 0..<3 { _ = try await seed(vault, .replay, issuedAt: 1_000_000 + Int64(second) * 1_000) }
        let session = try await chats(vault)
        session.openSnaps(in: .direct(author.id))
        try await waitFor { session.viewer.isWaitingForFrame }
        session.viewer.tapDelay = .seconds(60)
        session.closeSnap()
        try await Task.sleep(for: .milliseconds(50))
        session.closeSnap()
        XCTAssertTrue(session.showsSnaps)
        // The time counts from the first press, not from the ignored one.
        session.viewer.tapDelay = .milliseconds(50)
        session.closeSnap()
        XCTAssertFalse(session.showsSnaps)
        session.viewer.tapDelay = .zero
        await session.refresh()
        // The first press can come while it opens.
        session.openSnaps(in: .direct(author.id))
        while !session.viewer.isOpening, session.showsSnaps { await Task.yield() }
        XCTAssertTrue(session.viewer.isOpening)
        session.closeSnap()
        XCTAssertTrue(session.closeRequested)
        try await waitFor { !session.viewer.isOpening }
        if session.showsSnaps { // Otherwise it was cancelled before the spend.
            XCTAssertTrue(session.closeRequested)
            session.closeSnap()
        }
        XCTAssertFalse(session.showsSnaps)
        XCTAssertNil(session.alert)
    }

    func testTheFirstFrameLimitCountsOnlyTimeWithoutProgress() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let first = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS)
        let second = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS)
        let viewer = try await viewer(vault)
        viewer.frameTimeout = .milliseconds(400)
        try await viewer.openVideo(first, now: now)
        let loader = try XCTUnwrap(viewer.video?.loader)
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(100))
            try await loader.respond(to: 0..<1) { _ in }
        }
        XCTAssertTrue(viewer.isWaitingForFrame, "Bytes keep coming")
        try await waitFor { !viewer.isPresenting }
        // Mounting counts too, even if it comes late.
        try await viewer.openVideo(second, now: now)
        let player = try XCTUnwrap(viewer.video)
        try await Task.sleep(for: .milliseconds(300))
        await player.play()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(viewer.isWaitingForFrame)
        try await waitFor { !viewer.isPresenting }
    }

    func testBytesDoNotExtendTheWaitOnceAVideoCanPlay() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        let id = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS)
        let viewer = try await viewer(vault)
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video), loader = player.loader
        viewer.frameTimeout = .milliseconds(600)
        await player.play()
        try await waitFor { loader.onProgress == nil }
        XCTAssertTrue(viewer.isWaitingForFrame, "It has the full time from here")
        // It keeps looping unseen, and reads bytes all the time.
        let limit = ContinuousClock.now + .seconds(5)
        while viewer.isPresenting, ContinuousClock.now < limit {
            try? await loader.respond(to: 0..<1) { _ in }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(viewer.isPresenting)
    }

    func testInterruptingAWatchedVideoSaysThatPlaybackStopped() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        _ = try await seed(vault, .replay, .loop, clip: clip, durationMS: clip.durationMS)
        let session = try await chats(vault)
        let window = try mount(session)
        defer { window.isHidden = true }
        session.openSnaps(in: .direct(author.id))
        try await waitFor { session.viewer.isPresenting && !session.viewer.isWaitingForFrame }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance())
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.alert, "Playback stopped.")
    }

    func testAudioInterruptionEndsASequence() async throws {
        let vault = try Vault(namespace: namespace)
        _ = try await seed(vault, .replay)
        _ = try await seed(vault, .replay)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { _ in throw URLError(.badURL) }
        let session = Session(vault: vault, relay: relay, camera: Camera(), wall: { self.now })
        session.page = .chats
        session.active = true
        await session.refresh()
        session.openSnaps(in: .direct(author.id))
        try await waitFor { session.viewer.video != nil }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance())
        XCTAssertFalse(session.showsSnaps)
        XCTAssertEqual(session.alert, "Couldn’t open this snap.", "Nobody saw any of it")
        await session.refresh()
        XCTAssertEqual(session.inbox.activity[author.id]?.snaps, 1)
    }

    func testReplayEndsAtCappedDeliveryExpiry() async throws {
        let vault = try Vault(namespace: namespace)
        let id = try await seed(vault, .replay, .loop)
        let viewer = try await viewer(vault)
        try await viewer.openVideo(id, now: now)
        viewer.dismiss()
        now = Date(timeIntervalSince1970: 87_279)
        XCTAssertEqual(viewer.replayID, id)
        now += 1
        try await viewer.sweep()
        XCTAssertNil(viewer.replayID)
        XCTAssertThrowsError(try viewer.replayVideo())
        XCTAssertEqual(try leftovers(vault), [])
    }

    func testRevocationAndBlockedDeletion() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles, audio: true)
        let id = try await seed(vault, .saved, .loop, clip: clip)
        let peer = author.id
        let viewer = try await viewer(vault)
        try await viewer.openVideo(id, now: now)
        let player = try XCTUnwrap(viewer.video)
        await player.play()
        let av = try XCTUnwrap(player.layer.player)
        try await waitFor { av.timeControlStatus == .playing }
        let unrelated = await vault.viewingAccess(for: UUID())
        try await vault.transaction { _ in }
        XCTAssertFalse(unrelated.isValid)
        XCTAssertFalse(av.isMuted)
        let revoked = DispatchSemaphore(value: 0)
        let suspension = Task.detached(priority: .high) {
            defer { revoked.signal() }
            try await vault.transaction { $0.suspend(peer) }
        }
        XCTAssertEqual(revoked.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(viewer.isPresenting)
        XCTAssertTrue(av.isMuted)
        XCTAssertEqual(av.rate, 0)
        try await suspension.value
        try await waitFor { av.currentItem == nil }
        let blocked = try await vault.inspect { state, _ in Inbox(state).blockedCopies[peer] }
        XCTAssertEqual(blocked?.map(\.id), [id])
        try await viewer.deleteItem(id, in: .direct(peer))
        let state = try await vault.inspect { state, _ in state }
        XCTAssertNil(state.videoAssets[id])
        XCTAssertNil(state.history[id])
    }

    func testInvalidMediaAndMismatchedDurationCannotPlayOrRestoreView() async throws {
        let vault = try Vault(namespace: namespace)
        let clip = try await Self.movie(vault.videoFiles)
        for id in [try await seed(vault, .replay, clip: clip, durationMS: 1_000),
                   try await seed(vault, .replay, bytes: Data("#EXTM3U\nhttps://fixture.invalid/".utf8))] {
            let viewer = try await viewer(vault)
            try await viewer.openVideo(id, now: now)
            let player = try XCTUnwrap(viewer.video)
            await player.play()
            XCTAssertNil(player.layer.player)
            XCTAssertFalse(viewer.isPresenting)
            XCTAssertNil(viewer.replayID)
            let spent = try await vault.inspect { state, _ in state.videos[id] == nil }
            XCTAssertTrue(spent)
        }
    }

    func testMalformedAndPartialRanges() throws {
        let range = VideoResourceLoader.range
        XCTAssertEqual(try range(2, 5, 8, false, 20), 5..<10)
        XCTAssertEqual(try range(2, 2, .max, true, 20), 2..<20)
        XCTAssertEqual(try range(2, 2, 64, false, 20), 2..<20)
        XCTAssertThrowsError(try range(-1, 0, 8, false, 20))
        XCTAssertThrowsError(try range(2, 1, 8, false, 20))
        XCTAssertThrowsError(try range(2, 11, 8, false, 20))
        XCTAssertThrowsError(try range(2, 2, .max, false, 20))
        XCTAssertThrowsError(try range(.max, .max, 1, true, 20))
        XCTAssertThrowsError(try range(2, 2, -1, false, 20))
        XCTAssertThrowsError(try range(2, 2, 0, false, 20))
    }
}
