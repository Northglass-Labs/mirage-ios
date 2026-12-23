import CoreTransferable
import PhotosUI
import SwiftUI
import Synchronization

extension PhotoCodec {
    /// Reads any still image iOS can decode, whole and upright. ImageIO reduces it while decoding, so the
    /// size of the original doesn't matter. A Live Photo or animation gives its still.
    static func importImage(at url: URL) throws -> SealedPhoto {
        try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [
                kCGImageSourceShouldCache: false
            ] as CFDictionary), CGImageSourceGetCount(source) > 0 else { throw Failure.invalidImage }
            return try seal(downsample(source, edge: maximumEdge, index: CGImageSourceGetPrimaryImageIndex(source)))
        }
    }
}

/// A clear copy of a chosen photo. It exists only in protected scratch storage, and only as long as this
/// object, even if iOS delivers it after the person has left. Opening the vault sweeps up after a crash.
final class LibraryFile: Transferable, Sendable {
    let url: URL

    /// iOS gives the importer no context, so the loader leaves the destination here.
    private static let destination = Mutex<URL?>(nil)

    init(copying source: URL, to scratch: URL) throws {
        url = scratch.appending(path: UUID().uuidString).appendingPathExtension(source.pathExtension)
        // If this throws, Swift still runs deinit, because every property is set.
        // A copy made by the system could have the source's protection until it was changed.
        // This file is protected before anything is in it.
        try ProtectedFiles.write(Data(), to: url)
        let original = try FileHandle(forReadingFrom: source), copy = try FileHandle(forWritingTo: url)
        defer {
            try? original.close()
            try? copy.close()
        }
        var more = true
        while more {
            more = try autoreleasepool {
                guard let bytes = try original.read(upToCount: 1 << 20), !bytes.isEmpty else { return false }
                try copy.write(contentsOf: bytes)
                return true
            }
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            guard let scratch = destination.withLock({ $0 }) else { throw CocoaError(.fileNoSuchFile) }
            let file = try LibraryFile(copying: received.file, to: scratch)
            // iOS made its own clear copy for this app. Don't wait for the system to remove it.
            if !received.isOriginalFile { try? FileManager.default.removeItem(at: received.file) }
            return file
        }
    }

    static func loader(in vault: Vault, _ receive: @escaping @Sendable () async throws -> LibraryFile?) -> LibraryTray.Load {
        {
            let scratch = try vault.videoFiles.scratch
            destination.withLock { $0 = scratch }
            guard let file = try await receive() else { throw PhotoCodec.Failure.invalidImage }
            return file
        }
    }

    static func loader(for item: PhotosPickerItem, in vault: Vault) -> LibraryTray.Load {
        loader(in: vault) { try await item.loadTransferable(type: LibraryFile.self) }
    }
}

/// Decodes one photo at a time, away from the main thread.
actor LibraryImporter {
    func photo(from file: LibraryFile) throws -> (SealedPhoto, CGImage) {
        try Task.checkCancellation()
        let photo = try PhotoCodec.importImage(at: file.url)
        return try (photo, PhotoCodec.thumbnail(photo, edge: 320))
    }
}
