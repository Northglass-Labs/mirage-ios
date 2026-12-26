import CryptoKit
import Foundation
import SignalKit

/// A complete link lives in memory only. The vault retains just the challenge digest.
struct FriendLink: Sendable {
    static let lifetime: Int64 = 86_400_000
    let issuer: Card
    let challenge: Data
    let issuedAt: Int64
    let expiresAt: Int64
    /// What the issuer calls themselves. Whoever has the link can read it.
    let username: String?

    var challengeDigest: Data { Data(SHA256.hash(data: challenge)) }

    private init(issuer: Card, challenge: Data, issuedAt: Int64, expiresAt: Int64, username: String?, now: Int64) throws {
        guard Self.validWindow(issuedAt: issuedAt, expiresAt: expiresAt, now: now),
              challenge.count == 32, challenge.contains(where: { $0 != 0 }),
              SignalEngine.isValidIdentityKey(issuer.identityKey) else { throw Pairing.Failure.invalidInvite }
        self.issuer = issuer
        self.challenge = challenge
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.username = username.flatMap { Self.canCarry($0) ? $0 : nil }
    }

    /// In Build 9 a name for the friend followed the fixed part. A control character isn't valid in
    /// one, so that build drops a username instead of taking it for the friend's.
    private static let usernameMark: UInt8 = 1

    /// The rule for a name in a friend request.
    static func isValidName(_ value: String) -> Bool {
        value.utf8.count <= 4_096 && (1...45).contains(value.count)
            && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
            && value.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil
    }

    /// A link has to stay short.
    static func canCarry(_ name: String) -> Bool { name.utf8.count <= 256 && isValidName(name) }

    init(issuer: Card, username: String? = nil, now: Int64) throws {
        let (expiresAt, overflow) = now.addingReportingOverflow(Self.lifetime)
        guard !overflow else { throw Pairing.Failure.invalidInvite }
        let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try self.init(issuer: issuer, challenge: challenge, issuedAt: now, expiresAt: expiresAt,
                      username: username, now: now)
    }

    static func validWindow(issuedAt: Int64, expiresAt: Int64, now: Int64) -> Bool {
        // Allow the same five minutes of clock skew as chat, never past expiry.
        now >= 0 && issuedAt >= 0 && issuedAt - 300_000 <= now && expiresAt > now
            && expiresAt > issuedAt && expiresAt - issuedAt == lifetime
    }

    private static func prefix(origin: URL) throws -> String {
        guard let host = origin.host, !host.isEmpty, !host.contains("%"), host != "unconfigured.invalid",
              origin.absoluteString == "https://\(host)" || origin.absoluteString == "https://\(host)/" else {
            throw Relay.Failure.invalidEndpoint
        }
        return "https://\(host)/add#v1."
    }

    private static func encode(_ payload: Data) -> String {
        payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func url(origin: URL) throws -> URL {
        var payload = withUnsafeBytes(of: issuer.id.uuid) { Data($0) }
        payload.append(issuer.identityKey)
        payload.append(challenge)
        withUnsafeBytes(of: issuedAt.bigEndian) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: expiresAt.bigEndian) { payload.append(contentsOf: $0) }
        if let username { payload.append(contentsOf: [Self.usernameMark] + Array(username.utf8)) }
        let text = try Self.prefix(origin: origin) + Self.encode(payload)
        guard text.utf8.count <= 1024, let url = URL(string: text) else { throw Relay.Failure.invalidEndpoint }
        return url
    }

    static func parse(_ url: URL, origin: URL, now: Int64) throws -> FriendLink {
        let text = url.absoluteString, prefix = try prefix(origin: origin)
        // Match the wire spelling, before any decoding of paths, user info or fragments.
        guard text.utf8.count <= 1024, text.hasPrefix(prefix) else { throw Pairing.Failure.invalidInvite }
        let encoded = text.dropFirst(prefix.count)
        let base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        // v1 = UUID (16), Signal identity (33), challenge (32), two Int64 milliseconds (16).
        // The mark and a username in UTF-8 can follow. Builds before 9 refuse a link that has more.
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: base64 + padding), bytes.count >= 97,
              encode(bytes) == encoded else { throw Pairing.Failure.invalidInvite }
        let id = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        let key = bytes.subdata(in: 16..<49), challenge = bytes.subdata(in: 49..<81)
        let issuedAt = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 81, as: Int64.self).bigEndian }
        let expiresAt = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 89, as: Int64.self).bigEndian }
        return try FriendLink(issuer: Card(id: id, identityKey: key), challenge: challenge,
                              issuedAt: issuedAt, expiresAt: expiresAt,
                              username: bytes.dropFirst(97).first == usernameMark
                                  ? String(bytes: bytes.dropFirst(98), encoding: .utf8) : nil, now: now)
    }
}

extension FriendLink {
    /// Addresses that earlier builds put in their links.
    static let formerOrigins: [URL] = {
        let former = Bundle.main.object(forInfoDictionaryKey: "MirageFormerRelayURL") as? String ?? ""
        return former.isEmpty ? [] : [URL(string: former)].compactMap { $0 }
    }()

    /// The current address first. Its failure is the one to report.
    static func parse(_ url: URL, origins: [URL], now: Int64) throws -> FriendLink {
        var failure: Error?
        for origin in origins {
            do { return try parse(url, origin: origin, now: now) } catch { failure = failure ?? error }
        }
        throw failure ?? Pairing.Failure.invalidInvite
    }
}

struct FriendInvite: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let issuer: Card
    let challengeDigest: Data
    let issuedAt: Int64
    let expiresAt: Int64
    /// Who the link is for, as a note on this phone.
    let label: String?
    /// Stands in for a link when someone asked from this group.
    var group: UUID?
}

struct PendingFriendRequest: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    // The issuer creates a fresh local ID for every single-use invitation.
    // It never travels in the link. The wire request ID is chosen by the peer
    // and must never authorize an approval or decline.
    var reviewID: UUID? { inviteID }
    let inviteID: UUID?
    let issuer: Card
    let requester: Card
    let peerGeneration: UUID
    let challengeDigest: Data
    let issuedAt: Int64
    let expiresAt: Int64
    let name: String
    /// When they chose that name. Missing in a request from before Build 10.
    var named: Int64?
    /// Where they asked, unless it was with a link.
    var group: UUID?
}
