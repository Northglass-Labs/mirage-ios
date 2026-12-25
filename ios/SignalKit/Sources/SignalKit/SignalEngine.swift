import CryptoKit
import Foundation
import LibSignalClient

private enum EngineError: Error {
    case untrusted, missingRecord, unsupportedPacket, exhausted
}

/// Signal can't open this packet, and never will. This phone's own records are intact.
public struct UnreadablePacket: Error {}

private extension SignalError {
    // Not a damaged session or a failed callback, which say nothing about the packet.
    func isUnreadable(_ packet: Packet) -> Bool {
        switch self {
        case .invalidMessage, .duplicatedMessage, .sessionNotFound, .invalidKeyIdentifier: true
        // The packet and the session differ in this. libsignal gives every session version 4, so if the packet has
        // that, this phone's record of the session is wrong.
        case .unrecognizedMessageVersion: (try? packet.version()) != 4
        default: false
        }
    }
}

private func parse<Message>(_ message: () throws -> Message) throws -> Message {
    do { return try message() } catch is SignalError { throw UnreadablePacket() }
}

extension Packet {
    /// What says which session this belongs to. A first message has the session's base key. Any other has the key of the
    /// sender's current chain, and its place in that chain. libsignal keeps both keys as they are in a session record.
    func sessionKey() throws -> (key: Data, counter: Int?) {
        if kind == CiphertextMessage.MessageType.preKey.rawValue {
            return (try parse { try PreKeySignalMessage(bytes: bytes) }.baseKey.serialize(), nil)
        }
        let message = try parse { try SignalMessage(bytes: bytes) }
        return (message.senderRatchetKey.serialize(), Int(message.counter))
    }

    /// The version of the session it was written on. In a first message, the message inside it has that.
    func version() throws -> UInt32 {
        if kind == CiphertextMessage.MessageType.preKey.rawValue {
            return try parse { try PreKeySignalMessage(bytes: bytes) }.signalMessage.messageVersion
        }
        return try parse { try SignalMessage(bytes: bytes) }.messageVersion
    }
}

/// Use one engine per vault transaction. Commit its records only on success.
public final class SignalEngine {
    private let id: UUID
    private let store: Store
    private let context = NullContext()

    public init(id: UUID, records: SignalRecords, pins: [UUID: Data]) {
        self.id = id
        store = Store(state: records, pins: pins)
    }

    public func records() throws -> SignalRecords {
        store.state.dropSpentPrekeys()
        return store.state
    }

    /// Generate a fresh set of public prekeys, keeping the same local identity.
    public func bootstrap() throws -> PublicBundle {
        if store.state.identity == nil && store.state.registrationID == nil {
            store.state.identity = IdentityKeyPair.generate().serialize()
            store.state.registrationID = UInt32.random(in: 1...16380)
        }
        let identity = try store.identityKeyPair(context: context)
        let registration = try store.localRegistrationId(context: context)
        let keyID = store.state.nextID
        guard keyID < UInt32.max else { throw EngineError.exhausted }
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)
        let oneTime = PrivateKey.generate()
        let signed = PrivateKey.generate()
        let kyber = KEMKeyPair.generate()

        func sign(_ key: Data) -> PublicBundle.SignedKey {
            .init(id: keyID, key: key, signature: identity.privateKey.generateSignature(message: key))
        }
        let signedPublic = sign(signed.publicKey.serialize())
        let kyberPublic = sign(kyber.publicKey.serialize())
        let oneTimeRecord = try PreKeyRecord(id: keyID, privateKey: oneTime)
        let signedRecord = try SignedPreKeyRecord(
            id: keyID, timestamp: timestamp, privateKey: signed, signature: signedPublic.signature
        )
        let kyberRecord = try KyberPreKeyRecord(
            id: keyID, timestamp: timestamp, keyPair: kyber, signature: kyberPublic.signature
        )
        store.state.nextID += 1
        store.storePreKey(oneTimeRecord, id: keyID, context: context)
        store.storeSignedPreKey(signedRecord, id: keyID, context: context)
        store.storeKyberPreKey(kyberRecord, id: keyID, context: context)
        return PublicBundle(
            owner: id.uuidString.lowercased(), registrationID: registration,
            identityKey: identity.identityKey.serialize(), signed: signedPublic,
            oneTimeID: keyID, oneTimeKey: oneTime.publicKey.serialize(), kyber: kyberPublic
        )
    }

    /// The last-resort bundle that the relay should get now, or nil. Save the records before it is sent, and ask
    /// only once no other bundle waits to be published.
    public func lastResort(now: Int64) throws -> PublicBundle? {
        if let bundle = store.state.unansweredLastResort { return bundle }
        guard store.state.needsLastResort(now: now) else { return nil }
        let bundle = try bootstrap()
        store.state.addLastResort(bundle, now: now)
        return bundle
    }

    private func address(_ id: UUID) throws -> ProtocolAddress {
        try ProtocolAddress(name: id.uuidString.lowercased(), deviceId: 1)
    }

    /// `now` is when the 30 days begin after which Signal gives up on an answer. The new session begins in a record of
    /// its own. libsignal keeps only three older ones in the same record, and would drop the one they write on.
    public func establish(_ peer: PublicBundle, now: Int64) throws {
        guard let remote = UUID(uuidString: peer.owner), store.pins[remote] == peer.identityKey else {
            throw EngineError.untrusted
        }
        let bundle = try PreKeyBundle(
            registrationId: peer.registrationID, deviceId: 1,
            prekeyId: peer.oneTimeID, prekey: PublicKey(peer.oneTimeKey),
            signedPrekeyId: peer.signed.id, signedPrekey: PublicKey(peer.signed.key),
            signedPrekeySignature: peer.signed.signature, identity: IdentityKey(bytes: peer.identityKey),
            kyberPrekeyId: peer.kyber.id, kyberPrekey: KEMPublicKey(peer.kyber.key),
            kyberPrekeySignature: peer.kyber.signature
        )
        let before = store.state
        if let replaced = store.state.sessions[remote] {
            _ = try SessionRecord(bytes: replaced) // See `hasDamagedSession`.
            store.state.sessions[remote] = nil
            store.state.setAside = store.state.setAside ?? [:]
            store.state.setAside?[remote, default: []].insert(replaced, at: 0)
            store.state.limitSetAside(for: remote)
        }
        do {
            try processPreKeyBundle(
                bundle, for: address(remote), ourAddress: address(id),
                sessionStore: store, identityStore: store, now: date(now), context: context
            )
        } catch {
            store.state = before
            throw error
        }
    }

    /// Fails if `SignalRecords.canSeal` says no.
    public func seal(_ bytes: Data, to peer: UUID, now: Int64) throws -> Packet {
        guard store.pins[peer] != nil else { throw EngineError.untrusted }
        let message = try signalEncrypt(
            message: bytes, for: address(peer), localAddress: address(id),
            sessionStore: store, identityStore: store, now: date(now), context: context
        )
        return Packet(kind: message.messageType.rawValue, bytes: message.serialize())
    }

    /// Tries the current session record, then those that claims have replaced and that may open it. If one of these
    /// records can't be read, the packet may belong to that one, so it counts as unreadable only if all can be read.
    public func open(_ packet: Packet, from peer: UUID) throws -> Data {
        guard store.pins[peer] != nil else { throw EngineError.untrusted }
        var problem: Error?
        do { return try open(packet, from: peer, with: store) } catch let error as SignalError {
            if !error.isUnreadable(packet) { problem = error }
        }
        let records = store.state.setAside?[peer] ?? []
        for place in try places(of: packet, in: records) {
            // One session record and nothing else. Without a key this can't build a session, so it opens only what
            // belongs to one that is already there.
            let attempt = Store(state: SignalRecords(), pins: store.pins)
            attempt.state.sessions[peer] = records[place]
            do {
                let bytes = try open(packet, from: peer, with: attempt)
                guard let used = attempt.state.sessions[peer] else { throw EngineError.missingRecord }
                // Without what this message used up, it could be opened again.
                store.state.setAside?[peer]?[place] = used
                // It also holds the keys of what they skipped, and they decide how much that is.
                store.state.limitSetAside(for: peer)
                return bytes
            } catch let error as SignalError where error.isUnreadable(packet) {} catch { problem = problem ?? error }
        }
        if problem == nil { for record in records { _ = try SessionRecord(bytes: record) } }
        throw problem ?? UnreadablePacket()
    }

    /// Which replaced sessions to try, the newest first. If a session doesn't know a chain, libsignal works out every key
    /// up to the message's place in it before it can tell that the message isn't for that session. With 36 records,
    /// someone with a changed app could keep this phone busy for 16 seconds that way.
    private func places(of packet: Packet, in records: [Data]) throws -> [Int] {
        let (key, counter) = try packet.sessionKey()
        // An honest key is in one session only.
        if let place = records.firstIndex(where: { $0.range(of: key) != nil }) { return [place] }
        // No other record can open a first message without a key of this phone's.
        guard let counter else { return [] }
        // On all 36 if up to 2000 others came before it, and on the two newest whatever libsignal can still open.
        return records.indices.filter { max(counter, 1) * ($0 + 1) <= 72_000 }
    }

    private func open(_ packet: Packet, from peer: UUID, with store: Store) throws -> Data {
        switch CiphertextMessage.MessageType(rawValue: packet.kind) {
        case .preKey:
            try signalDecryptPreKey(
                message: parse { try PreKeySignalMessage(bytes: packet.bytes) },
                from: address(peer), localAddress: address(id),
                sessionStore: store, identityStore: store, preKeyStore: store,
                signedPreKeyStore: store, kyberPreKeyStore: store, context: context
            )
        case .whisper:
            try signalDecrypt(
                message: parse { try SignalMessage(bytes: packet.bytes) }, from: address(peer), to: address(id),
                sessionStore: store, identityStore: store, context: context
            )
        default:
            throw EngineError.unsupportedPacket
        }
    }
}

private final class Store: IdentityKeyStore, SessionStore, PreKeyStore, SignedPreKeyStore, KyberPreKeyStore {
    var state: SignalRecords
    let pins: [UUID: Data]

    init(state: SignalRecords, pins: [UUID: Data]) {
        self.state = state
        self.pins = pins
    }

    private func required<T>(_ value: T?) throws -> T {
        guard let value else { throw EngineError.missingRecord }
        return value
    }

    // A packet names the prekeys it needs. Missing ones were spent, so nothing can open it now.
    private func prekey(_ record: Data?) throws -> Data {
        guard let record else { throw SignalError.invalidKeyIdentifier("spent") }
        return record
    }

    private func peer(_ address: ProtocolAddress) throws -> UUID {
        guard address.deviceId == 1, let id = UUID(uuidString: address.name) else {
            throw EngineError.untrusted
        }
        return id
    }

    func identityKeyPair(context: StoreContext) throws -> IdentityKeyPair {
        try IdentityKeyPair(bytes: required(state.identity))
    }

    func localRegistrationId(context: StoreContext) throws -> UInt32 {
        try required(state.registrationID)
    }

    func identity(for address: ProtocolAddress, context: StoreContext) throws -> IdentityKey? {
        try pins[peer(address)].map { try IdentityKey(bytes: $0) }
    }

    func isTrustedIdentity(
        _ identity: IdentityKey, for address: ProtocolAddress, direction: Direction, context: StoreContext
    ) throws -> Bool {
        try pins[peer(address)] == identity.serialize()
    }

    func saveIdentity(
        _ identity: IdentityKey, for address: ProtocolAddress, context: StoreContext
    ) throws -> IdentityChange {
        guard try pins[peer(address)] == identity.serialize() else { throw EngineError.untrusted }
        return .newOrUnchanged
    }

    func loadSession(for address: ProtocolAddress, context: StoreContext) throws -> SessionRecord? {
        try state.sessions[peer(address)].map { try SessionRecord(bytes: $0) }
    }

    func loadExistingSessions(for addresses: [ProtocolAddress], context: StoreContext) throws -> [SessionRecord] {
        try addresses.map { try required(loadSession(for: $0, context: context)) }
    }

    func storeSession(_ record: SessionRecord, for address: ProtocolAddress, context: StoreContext) throws {
        state.sessions[try peer(address)] = record.serialize()
    }

    func loadPreKey(id: UInt32, context: StoreContext) throws -> PreKeyRecord {
        try PreKeyRecord(bytes: prekey(state.oneTime[id]))
    }

    func storePreKey(_ record: PreKeyRecord, id: UInt32, context: StoreContext) {
        state.oneTime[id] = record.serialize()
    }

    // The keys of a last-resort bundle stay for the next person who was given it. Throwing here would undo the
    // whole message, as the session is stored by now.
    func removePreKey(id: UInt32, context: StoreContext) {
        if state.lastResort?[id] == nil { state.oneTime[id] = nil }
    }

    func loadSignedPreKey(id: UInt32, context: StoreContext) throws -> SignedPreKeyRecord {
        try SignedPreKeyRecord(bytes: prekey(state.signed[id]))
    }

    func storeSignedPreKey(_ record: SignedPreKeyRecord, id: UInt32, context: StoreContext) {
        state.signed[id] = record.serialize()
    }

    func loadKyberPreKey(id: UInt32, context: StoreContext) throws -> KyberPreKeyRecord {
        try KyberPreKeyRecord(bytes: prekey(state.kyber[id]))
    }

    func storeKyberPreKey(_ record: KyberPreKeyRecord, id: UInt32, context: StoreContext) {
        state.kyber[id] = record.serialize()
    }

    // libsignal asks this before it stores the session of a first message. If the session is still here from
    // earlier, it finds a repeat without asking.
    func markKyberPreKeyUsed(id: UInt32, signedPreKeyId: UInt32, baseKey: PublicKey, context: StoreContext) throws {
        switch state.lastResort?[id]?.accepted.insert(baseKey.serialize()).inserted {
        case nil: state.kyber[id] = nil // Every other bundle has its own single-use Kyber key.
        case true?: break
        case false?: throw SignalError.invalidMessage("accepted before")
        }
    }
}

private func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

public struct FingerprintView: Sendable {
    fileprivate let value: Fingerprint
    public var number: String { value.displayable.formatted }
    public var scannable: Data { value.scannable.encoding }

    public func matches(_ qr: Data) throws -> Bool {
        try value.scannable.compare(againstEncoding: qr)
    }
}

extension SignalEngine {
    public static func isValidIdentityKey(_ key: Data) -> Bool {
        guard key.count == 33, key.dropFirst().contains(where: { $0 != 0 }),
              let identity = try? IdentityKey(bytes: key) else { return false }
        return identity.serialize() == key
    }

    public func fingerprint(for peer: UUID, key: Data) throws -> FingerprintView {
        let remote = try IdentityKey(bytes: key)
        guard remote.serialize() == key, peer != id else { throw EngineError.untrusted }
        let local = try store.identityKeyPair(context: context)
        return try FingerprintView(value: NumericFingerprintGenerator(iterations: 5200).create(
            version: 2, localIdentifier: withUnsafeBytes(of: id.uuid) { Data($0) },
            localKey: local.publicKey, remoteIdentifier: withUnsafeBytes(of: peer.uuid) { Data($0) },
            remoteKey: remote.publicKey
        ))
    }

    public static func presentedKey(_ packet: Packet) throws -> Data? {
        guard packet.kind == CiphertextMessage.MessageType.preKey.rawValue else { return nil }
        return try parse { try PreKeySignalMessage(bytes: packet.bytes) }.identityKey.serialize()
    }
}

extension SignalRecords {
    /// With all that they replaced.
    public mutating func forgetSession(with peer: UUID) {
        sessions[peer] = nil
        setAside?[peer] = nil
    }
    /// Whether this phone has exchanged anything with them, or tried to.
    public func hasSession(with peer: UUID) -> Bool { sessions[peer] != nil }

    /// Whether this phone can't read what it saved of the session with them. A new one must not take its place then.
    /// What they have sent would count as unreadable and be lost, though nothing is wrong with it.
    public func hasDamagedSession(with peer: UUID) -> Bool {
        sessions[peer].map { (try? SessionRecord(bytes: $0)) == nil } ?? false
    }

    /// Whether it takes a new bundle to write to them. Ask this before claiming one. It throws if the session can't be
    /// read, as the bundle would be used up for nothing then.
    public func needsBundle(for peer: UUID, now: Int64) throws -> Bool {
        if let session = sessions[peer] { _ = try SessionRecord(bytes: session) }
        return !canSeal(for: peer, now: now)
    }

    /// Changes with whatever opens or is sealed on a session with them, and tells nothing about the session. Nil without one.
    public func sessionDigest(with peer: UUID) -> Data? {
        guard let session = sessions[peer] else { return nil }
        var hash = SHA256()
        for record in [session] + (setAside?[peer] ?? []) { hash.update(data: record) }
        return Data(hash.finalize())
    }

    /// Whether this phone can write to them without a new bundle. Signal gives up on a session that this phone
    /// began once it has gone unanswered for 30 days. One that was answered lasts, however old it is. The session
    /// also has to have PQXDH and SPQR, but every session of libsignal 0.110.0 has both.
    public func canSeal(for peer: UUID, now: Int64) -> Bool {
        guard let session = sessions[peer].flatMap({ try? SessionRecord(bytes: $0) }) else { return false }
        return session.hasCurrentState(now: date(now))
    }
}
