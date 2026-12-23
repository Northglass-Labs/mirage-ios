import CryptoKit
import Security
import XCTest
@testable import Mirage

@MainActor
final class VideoPartsTests: XCTestCase {
    private let namespace = UUID()
    private var directory: URL { URL.applicationSupportDirectory.appending(path: namespace.uuidString) }
    private var root: URL { URL.temporaryDirectory.appending(path: namespace.uuidString) }
    private let files = FileManager.default

    override func tearDown() async throws {
        try? files.removeItem(at: root)
        try? files.removeItem(at: directory)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Mirage.Vault",
                       kSecAttrAccount: namespace.uuidString] as CFDictionary)
    }

    private func source(_ bytes: Data) throws -> URL {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: UUID().uuidString + ".mp4")
        try bytes.write(to: file, options: .completeFileProtection)
        return file
    }

    func testPartBoundaryAndTamper() throws {
        var bytes = Data(repeating: 3, count: 4_194_276)
        bytes.append(7)
        let file = try source(bytes)
        let id = UUID(uuidString: "00112233-4455-4677-8899-AABBCCDDEEFF")!
        let video = try VideoParts.seal(file: file, in: root, id: id)
        XCTAssertTrue(files.fileExists(atPath: file.path))
        XCTAssertEqual(video.key.count, 32)
        XCTAssertEqual(video.manifest.attachmentID, id)
        let parts = video.manifest.parts
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0].size, 4_194_304)
        XCTAssertEqual(parts[1].size, 29)
        let range: Range<Int64> = 4_194_274..<4_194_277
        XCTAssertEqual(try VideoParts.read(range, from: video, in: root), Data([3, 3, 7]))

        let asset = root.appending(path: video.assetID.uuidString)
        let url = asset.appending(path: "1.part")
        var last = try Data(contentsOf: url)
        XCTAssertEqual(last.count, 29)
        XCTAssertEqual(parts[1].digest, Data(SHA256.hash(data: last)))
        let first = try Data(contentsOf: asset.appending(path: "0.part"))
        XCTAssertNotEqual(first.prefix(12), last.prefix(12))
        XCTAssertEqual(parts[0].digest, Data(SHA256.hash(data: first)))
        // An independent wire fixture catches a mutually incompatible sealer and reader.
        let aad = Data("MirageVideo".utf8) + Data([
            1, 0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x46, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
            0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0x3f, 0xff, 0xe5
        ])
        XCTAssertEqual(try AES.GCM.open(AES.GCM.SealedBox(combined: last),
                                        using: SymmetricKey(data: video.key), authenticating: aad), Data([7]))
        last[12] ^= 1
        try last.write(to: url)
        XCTAssertThrowsError(try VideoParts.read(range, from: video, in: root))
        let modified = VideoManifest.Part(index: 1, size: 29, digest: Data(SHA256.hash(data: last)))
        let forged = SealedVideo(manifest: .init(attachmentID: id, parts: [parts[0], modified]),
                                 key: video.key, assetID: video.assetID)
        XCTAssertThrowsError(try VideoParts.read(range, from: forged, in: root))
        try last.dropLast().write(to: url)
        XCTAssertThrowsError(try VideoParts.read(range, from: video, in: root))
    }

    func testRejectSwappedAndDuplicatePartsAndInvalidRanges() throws {
        let video = try VideoParts.seal(file: source(Data(count: 8_388_552)), in: root, id: UUID())
        let range: Range<Int64> = 1..<4_194_305
        XCTAssertEqual(try VideoParts.read(range, from: video, in: root).count, 4_194_304)
        for invalid: Range<Int64> in [-1..<0, .min ..< .max, 0 ..< .max, 8_388_552..<8_388_553, 0..<4_194_305] {
            XCTAssertThrowsError(try VideoParts.read(invalid, from: video, in: root))
        }
        let directory = root.appending(path: video.assetID.uuidString)
        let a = directory.appending(path: "0.part"), b = directory.appending(path: "1.part")
        let first = try Data(contentsOf: a), second = try Data(contentsOf: b)
        try first.write(to: b)
        XCTAssertThrowsError(try VideoParts.read(range, from: video, in: root))
        try second.write(to: a)
        XCTAssertThrowsError(try VideoParts.read(range, from: video, in: root))
        let swapped = video.manifest.parts.reversed().enumerated().map {
            VideoManifest.Part(index: $0.offset, size: $0.element.size, digest: $0.element.digest)
        }
        let manifest = VideoManifest(attachmentID: video.manifest.attachmentID, parts: swapped)
        let forged = SealedVideo(manifest: manifest, key: video.key, assetID: video.assetID)
        XCTAssertThrowsError(try VideoParts.read(range, from: forged, in: root))
    }

    func testRejectEmptyAndOverCapWithoutLeavingParts() throws {
        for size: UInt64 in [0, 503_313_121] {
            let file = try source(Data())
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: size)
            try handle.close()
            XCTAssertThrowsError(try VideoParts.seal(file: file, in: root, id: UUID()))
            XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), [file.lastPathComponent])
            try files.removeItem(at: file)
        }
    }
}

extension VideoPartsTests {
    /// What this process uses now, and the most it has ever used.
    private var footprint: (now: Int64, peak: Int64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return (Int64(info.phys_footprint), info.ledger_phys_footprint_peak)
    }

    // Seal and read in parts. Only the peak shows that nothing held the whole clip.
    func testLargestClipFits120PartsWithoutLoadingIt() throws {
        let file = try source(Data())
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(VideoLimit.bytes))
        try handle.close()
        let before = footprint
        let video = try VideoParts.seal(file: file, in: root, id: UUID())
        XCTAssertEqual(video.manifest.parts.count, 120)
        XCTAssertEqual(try video.manifest.validate(), 500_000_000)
        try VideoParts.authenticate(video, in: root)
        XCTAssertEqual(try VideoParts.read(499_999_999..<500_000_000, from: video, in: root), Data([0]))
        // The peak is for the whole process. An earlier test that used more makes this weaker.
        XCTAssertLessThan(footprint.peak - max(before.now, before.peak), 60_000_000)
    }

    private func checkProtection(_ url: URL) throws {
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        let attributes = try files.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
        #endif
    }

    func testSealingKeepsProtectedScratchUntilStartupSweep() throws {
        let storage = try Vault(namespace: namespace).videoFiles
        for folder in [storage.staging, storage.committed, storage.scratch] {
            try checkProtection(folder)
        }
        let external = try source(Data([42]))
        XCTAssertThrowsError(try storage.sealRecording(file: external, id: UUID()))
        XCTAssertEqual(try Data(contentsOf: external), Data([42]))
        let draft = try storage.newRecording(reserving: 100)
        try Data([1, 2, 3]).write(to: draft)
        let sealed = try storage.sealRecording(file: draft, id: UUID())
        XCTAssertEqual(try Data(contentsOf: draft), Data([1, 2, 3]))
        let staged = storage.staging.appending(path: sealed.assetID.uuidString)
        try checkProtection(staged)
        try checkProtection(staged.appending(path: "0.part"))
        let bad = try storage.newRecording(reserving: 100)
        try Data().write(to: bad)
        XCTAssertThrowsError(try storage.sealRecording(file: bad, id: UUID()))
        XCTAssertTrue(files.fileExists(atPath: bad.path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.staging.path), [sealed.assetID.uuidString])
        let interrupted = try storage.newRecording(reserving: 100)
        try Data([1]).write(to: interrupted)
        _ = try Vault(namespace: namespace)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.scratch.path), [])
        XCTAssertFalse(files.fileExists(atPath: staged.path))
    }

    func testScratchSweepNeverFollowsExternalDirectory() throws {
        let storage = try Vault(namespace: namespace).videoFiles
        let external = try source(Data([7]))
        try files.removeItem(at: storage.scratch)
        try files.createSymbolicLink(at: storage.scratch, withDestinationURL: root)
        let linked = storage.scratch.appending(path: external.lastPathComponent)
        XCTAssertThrowsError(try storage.sealRecording(file: linked, id: UUID()))
        XCTAssertThrowsError(try Vault(namespace: namespace))
        XCTAssertEqual(try Data(contentsOf: external), Data([7]))
    }

    func testVideoRollbackWhenKeyReadFails() async throws {
        try await checkVideoRollback(on: .fileReadNoPermission) {
            let status = SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "Mirage.Vault",
                                        kSecAttrAccount: namespace.uuidString] as CFDictionary)
            XCTAssertEqual(status, errSecSuccess)
        }
    }

    func testVideoRollbackWhenSnapshotReadFails() async throws {
        try await checkVideoRollback(on: .fileReadNoSuchFile) {
            try files.removeItem(at: directory.appending(path: "snapshot"))
        }
    }

    func testWrongPublicationDirectionCannotConsumeStagedFiles() async throws {
        let vault = try Vault(namespace: namespace)
        let storage = try vault.videoFiles
        let video = try VideoParts.seal(file: source(Data([2])), in: storage.staging, id: UUID())
        do {
            try await vault.transaction(promotingDownload: video.assetID) { _ in ((), video) }
            XCTFail("Promoted an unregistered download")
        } catch VideoParts.Failure.invalidPart {}
        XCTAssertEqual(try VideoParts.read(0..<1, from: video, in: storage.staging), Data([2]))
        try await vault.transaction { $0.videoDownloads[video.assetID] = video.manifest }
        do {
            try await vault.transaction(publishingVideo: video) { _ in }
            XCTFail("Took ownership of a registered download")
        } catch VideoParts.Failure.invalidPart {}
        XCTAssertEqual(try VideoParts.read(0..<1, from: video, in: storage.staging), Data([2]))
    }

    private func checkVideoRollback(on expected: CocoaError.Code, failRead: () throws -> Void) async throws {
        let vault = try Vault(namespace: namespace)
        let storage = try vault.videoFiles
        let outgoing = try VideoParts.seal(file: source(Data([1])), in: storage.staging, id: UUID())
        let download = SealedVideo(manifest: outgoing.manifest, key: outgoing.key, assetID: UUID())
        try await vault.transaction { $0.videoDownloads[download.assetID] = download.manifest }
        let part = try VideoParts.ciphertext(outgoing.manifest.parts[0], assetID: outgoing.assetID, in: storage.staging)
        try storage.stage(part, index: 0, for: download.manifest, assetID: download.assetID)
        try failRead()
        do {
            try await vault.transaction(publishingVideo: outgoing) { _ in }
            XCTFail("Published without opening the vault")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, expected)
        }
        XCTAssertFalse(files.fileExists(atPath: storage.staging.appending(path: outgoing.assetID.uuidString).path))
        do {
            try await vault.transaction(promotingDownload: download.assetID) { _ in ((), download) }
            XCTFail("Promoted a download without opening the vault")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, expected)
        }
        XCTAssertEqual(try VideoParts.ciphertext(download.manifest.parts[0], assetID: download.assetID,
                                                 in: storage.staging), part)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.committed.path), [])
    }

    func testRecoverInterruptedVideoCommit() async throws {
        let storage = try Vault(namespace: namespace).videoFiles
        let lowDisk = try Vault(namespace: namespace, videoCapacity: { _ in 0 })
        XCTAssertThrowsError(try lowDisk.videoFiles.newRecording(reserving: 1))
        let outOfSpace = try VideoParts.seal(file: source(Data([5])), in: storage.staging, id: UUID())
        do {
            try await lowDisk.transaction(publishingVideo: outOfSpace) { state in
                state.videoQuality = .uhd30
            }
            XCTFail("Video published without space for the snapshot")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.committed.path), [])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.staging.path), [])

        let failing = try Vault(namespace: namespace, writeFile: { _, _, _ in
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.committed.path).count, 1)
            throw CocoaError(.fileWriteUnknown)
        })
        let failed = try VideoParts.seal(file: source(Data([6])), in: storage.staging, id: UUID())
        do {
            try await failing.transaction(publishingVideo: failed) { state in
                state.videoQuality = .hd60
            }
            XCTFail("Ignored a snapshot write failure")
        } catch CocoaError.fileWriteUnknown {}
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.committed.path), [])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.staging.path), [])

        // The process can die between publishing ciphertext and replacing the old snapshot.
        let orphan = try VideoParts.seal(file: source(Data([7])), in: storage.staging, id: UUID())
        try files.moveItem(at: storage.staging.appending(path: orphan.assetID.uuidString),
                           to: storage.committed.appending(path: orphan.assetID.uuidString))
        let recovered = try Vault(namespace: namespace)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.committed.path), [])
        let unchanged = try await recovered.inspect { state, _ in state.videoAssets.isEmpty && state.videoQuality == nil }
        XCTAssertTrue(unchanged)

        let committed = try VideoParts.seal(file: source(Data([8])), in: storage.staging, id: UUID())
        try await recovered.transaction(publishingVideo: committed) { state in
            state.videoQuality = .hd60
        }
        let reopened = try Vault(namespace: namespace)
        let state = try await reopened.inspect { state, _ in state }
        XCTAssertEqual(state.videoAssets, [committed.assetID: committed.manifest])
        XCTAssertEqual(state.videoQuality, .hd60)
        XCTAssertNil(try PropertyListEncoder().encode(state).range(of: committed.key))
        XCTAssertEqual(try VideoParts.read(0..<1, from: committed, in: storage.committed), Data([8]))
        try checkProtection(storage.committed.appending(path: committed.assetID.uuidString))
        try await reopened.transaction { $0.videoAssets[committed.assetID] = nil }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.committed.path), [])
    }

    func testInterruptedDownloadSurvivesCrashAndAuthenticatesBeforeCommit() async throws {
        let vault = try Vault(namespace: namespace)
        let storage = try vault.videoFiles
        let outgoing = try VideoParts.seal(file: source(Data([5, 4])), in: root, id: UUID())
        let manifest = outgoing.manifest
        let id = UUID()
        try await vault.transaction { $0.videoDownloads[id] = manifest }
        let part = try VideoParts.ciphertext(manifest.parts[0], assetID: outgoing.assetID, in: root)
        XCTAssertThrowsError(try storage.stage(Data(count: 30), index: 0, for: manifest, assetID: id))
        try storage.stage(part, index: 0, for: manifest, assetID: id)
        let download = storage.staging.appending(path: id.uuidString)
        try files.moveItem(at: download, to: storage.committed.appending(path: id.uuidString))
        let recovered = try Vault(namespace: namespace)
        XCTAssertEqual(try VideoParts.ciphertext(manifest.parts[0], assetID: id, in: storage.staging), part)
        let wrong = SealedVideo(manifest: manifest, key: Data(count: 32), assetID: id)
        do {
            try await recovered.transaction(promotingDownload: id) { state in
                state.videoQuality = .hd60
                return ((), wrong)
            }
            XCTFail("A failed tag check advanced local state")
        } catch CryptoKitError.authenticationFailure {}
        let previous = try await recovered.inspect { state, _ in state }
        XCTAssertEqual(previous.videoDownloads, [id: manifest])
        XCTAssertTrue(previous.videoAssets.isEmpty)
        XCTAssertNil(previous.videoQuality)
        let video = SealedVideo(manifest: manifest, key: outgoing.key, assetID: id)
        let failing = try Vault(namespace: namespace, replace: { _, _ in throw CocoaError(.fileWriteUnknown) })
        do {
            try await failing.transaction(promotingDownload: id) { _ in ((), video) }
            XCTFail("Published despite a failed snapshot replacement")
        } catch CocoaError.fileWriteUnknown {}
        XCTAssertEqual(try VideoParts.ciphertext(manifest.parts[0], assetID: id, in: storage.staging), part)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.committed.path), [])
        let retry = try Vault(namespace: namespace)
        try await retry.transaction(promotingDownload: id) { _ in ((), video) }
        let reopened = try Vault(namespace: namespace)
        let state = try await reopened.inspect { state, _ in state }
        XCTAssertTrue(state.videoDownloads.isEmpty)
        XCTAssertEqual(state.videoAssets, [id: manifest])
        XCTAssertEqual(try VideoParts.read(0..<2, from: video, in: storage.committed), Data([5, 4]))
    }

    func testOnlyValidatedPublicationsCanAddReferences() async throws {
        let vault = try Vault(namespace: namespace)
        let video = try VideoParts.seal(file: source(Data([9])), in: vault.videoFiles.staging, id: UUID())
        do {
            try await vault.transaction { $0.videoAssets[video.assetID] = video.manifest }
            XCTFail("Committed an unverified asset")
        } catch VideoParts.Failure.invalidPart {}
        do {
            try await vault.transaction { $0.videoDownloads[video.assetID] = VideoManifest(parts: []) }
            XCTFail("Persisted a malformed download that would prevent reopening the vault")
        } catch VideoDescriptor.Failure.invalidManifest {}
        let restarted = try Vault(namespace: namespace)
        let state = try await restarted.inspect { state, _ in state }
        XCTAssertTrue(state.videoAssets.isEmpty)
        XCTAssertTrue(state.videoDownloads.isEmpty)
    }
}
