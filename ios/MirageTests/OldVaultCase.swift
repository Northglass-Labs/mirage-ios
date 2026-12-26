import CryptoKit
import UIKit
import XCTest
@testable import Mirage

/// What two phones had stored on an older build. That build's own code wrote it.
struct OldVault: Decodable {
    struct Phone: Decodable {
        let card: Card
        let key: Data
        let files: [String: Data]
    }
    let writtenAt: Date
    let author: Phone
    let friend: Phone
    // What the relay kept: the group, and the reservation of a half-finished video.
    let group: Data
    let reservation: Data?
}

/// Two friends update from an older build. The author was offline with one of everything queued.
@MainActor
class OldVaultCase: XCTestCase {
    private(set) var fixture: OldVault!
    let mail = ClipRelay()
    private var namespaces: [UUID] = []
    /// Soon after the update. Everything queued has a day to arrive.
    var now: Date { fixture.writtenAt + 60 }

    func load(_ name: String) throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "plist"))
        fixture = try PropertyListDecoder().decode(OldVault.self, from: Data(contentsOf: file))
    }

    override func tearDown() async throws {
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            LegacyDeviceKey(account: id.uuidString).rollbackCreation()
            for url in [folder(id), old(id).directory] { try? FileManager.default.removeItem(at: url) }
        }
    }

    func folder(_ namespace: UUID) -> URL { StoreLocation.namespace(namespace).directory }

    func old(_ namespace: UUID) -> LegacyStore {
        LegacyStore(directory: folder(namespace).appendingPathExtension("old"), key: LegacyDeviceKey(account: namespace.uuidString))
    }

    /// Put back the files and the key that the older build left.
    func install(_ stored: OldVault.Phone) throws -> UUID {
        let namespace = UUID()
        namespaces.append(namespace)
        for (path, bytes) in stored.files {
            let file = old(namespace).directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        try old(namespace).key.create(SymmetricKey(data: stored.key))
        return namespace
    }

    /// As the app does at every launch.
    func open(_ namespace: UUID) throws -> Vault { try Vault(location: .namespace(namespace), moving: old(namespace)) }

    func update(_ stored: OldVault.Phone) throws -> GroupPhone {
        let namespace = try install(stored)
        let relay = try Relay(base: URL(string: "https://fixture.invalid")!) { [mail] in try await mail.respond($0) }
        return GroupPhone(namespace: namespace, card: stored.card, vault: try open(namespace), relay: relay)
    }

    func drain(_ phone: GroupPhone) async throws {
        for _ in 0..<8 {
            if try await !phone.exchange.sync(now: now) { return }
        }
        XCTFail("Still busy")
    }

    func item(_ content: ChatItem.Content, in state: LocalState, group: Bool, outgoing: Bool) throws -> ChatItem {
        let found = state.history.values.filter { $0.content == content && ($0.group != nil) == group && $0.outgoing == outgoing }
        XCTAssertEqual(found.count, 1, "\(content)")
        return try XCTUnwrap(found.first)
    }

    func viewer(_ phone: GroupPhone, in thread: ConversationID) async throws -> Viewer {
        let viewer = Viewer(vault: phone.vault, wall: { [now] in now }, monotonic: { .now })
        viewer.update(try await phone.vault.inspect { VerifiedThread(for: thread, state: $0, vault: $1) }, deadline: nil)
        return viewer
    }

    func assertPhoto(_ item: ChatItem, on phone: GroupPhone, is color: [Double], _ name: String) async throws {
        let viewer = try await viewer(phone, in: item.conversation)
        defer { viewer.setActive(false) }
        let image = try await viewer.open(item.id, now: now)
        XCTAssertEqual([image.width, image.height], [40, 30], name)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        for (value, expected) in zip(pixel, color) { XCTAssertEqual(Double(value) / 255, expected, accuracy: 0.05, name) }
    }

    func assertPlays(_ item: ChatItem, on phone: GroupPhone, _ name: String) async throws {
        let copy = try await phone.state().videos[item.id]
        let descriptor = try XCTUnwrap(copy, name)
        XCTAssertTrue(descriptor.quality == .hd60 && !descriptor.hasAudio && descriptor.caption == nil, name)
        let viewer = try await viewer(phone, in: item.conversation)
        defer { viewer.setActive(false) }
        try await viewer.openVideo(item.id, now: now)
        let player = try XCTUnwrap(viewer.video, name)
        await player.play()
        XCTAssertNotNil(player.layer.player?.currentItem, name)
    }

    /// Every value that the older build stored and this build lost or changed. Swift writes sets, and dictionaries
    /// without text keys, as lists in any order.
    func lost(_ old: Any, in new: Any, at path: String = "") -> [String] {
        if let old = old as? [String: Any], let new = new as? [String: Any] {
            return old.flatMap { key, value in
                // The one change that is meant: a snap sent as "once" is now a limited view like the others, and is
                // stored under their name.
                if key == "retention", value as? String == "once", new[key] as? String == "replay" { return [String]() }
                return new[key].map { lost(value, in: $0, at: path + "/" + key) } ?? [path + "/" + key]
            }
        }
        if let old = old as? [Any], let new = new as? [Any] {
            var rest = new
            for value in old {
                guard let index = rest.firstIndex(where: { lost(value, in: $0).isEmpty }) else { return [path] }
                rest.remove(at: index)
            }
            return rest.isEmpty ? [] : [path]
        }
        return (old as? NSObject) == (new as? NSObject) ? [] : [path]
    }

    /// The photos and videos that the older build stored as "once".
    private func sentOnce(in old: Any) throws -> [UUID] {
        // Swift writes this dictionary as a list of IDs and items by turns.
        let history = try XCTUnwrap((old as? [String: Any])?["history"] as? [Any])
        return try history.compactMap { $0 as? [String: Any] }.filter { item in
            (item["content"] as? [String: Any])?.values.contains { ($0 as? [String: Any])?["retention"] as? String == "once" } == true
        }.map { try XCTUnwrap(($0["id"] as? String).flatMap(UUID.init)) }
    }

    func checkNothingIsLost() async throws {
        for (name, stored) in [("author", fixture.author), ("friend", fixture.friend)] {
            let phone = try update(stored)
            let box = try AES.GCM.SealedBox(combined: XCTUnwrap(stored.files["snapshot"]))
            let old = try PropertyListSerialization.propertyList(
                from: AES.GCM.open(box, using: SymmetricKey(data: stored.key)), format: nil)
            let once = try sentOnce(in: old)
            XCTAssertFalse(once.isEmpty, name)
            // As moved, and again after this build has written something.
            for step in ["moved", "saved"] {
                let state = try await open(phone.namespace).inspect { state, _ in state }
                let new = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(state), format: nil)
                XCTAssertEqual(lost(old, in: new), [], "\(name) \(step)")
                for id in once {
                    switch state.history[id]?.content {
                    case .photo(.replay, _), .video(.replay, _, _): break
                    case let content: XCTFail("Not a limited view: \(String(describing: content)). \(name) \(step)")
                    }
                    // Its key is here only until it is opened.
                    if let photo = state.inbox.first(where: { $0.id == id }) { XCTAssertEqual(photo.snap.retention, .replay, name) }
                }
                XCTAssertEqual(state.cameraRollExplained, step == "saved" ? true : nil, name)
                for (path, bytes) in stored.files where path != "snapshot" {
                    XCTAssertEqual(try? Data(contentsOf: folder(phone.namespace).appending(path: path)), bytes, "\(name) \(step)")
                }
                // The older build had no such value.
                try await phone.vault.transaction { $0.cameraRollExplained = true }
            }
        }
    }
}
