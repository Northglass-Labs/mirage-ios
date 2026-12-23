import Foundation
import LibSignalClient

private enum EngineError: Error {
    case untrusted, missingRecord, unsupportedPacket, exhausted
}

/// Signal can't open this packet, and never will. This phone's own records are intact.
public struct UnreadablePacket: Error {}

private extension SignalError {
    // Not a damaged session or a failed callback, which say nothing about the packet.
    var isUnreadable: Bool {
        switch self {
        case .invalidMessage, .duplicatedMessage, .sessionNotFound, .invalidKeyIdentifier: true
        default: false
        }
    }
}

private func parse<Message>(_ message: () throws -> Message) throws -> Message {
    do { return try message() } catch is SignalError { throw UnreadablePacket() }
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

    public func records() throws -> SignalRecords { store.state }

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

    private func address(_ id: UUID) throws -> ProtocolAddress {
        try ProtocolAddress(name: id.uuidString.lowercased(), deviceId: 1)
    }

    public func establish(_ peer: PublicBundle) throws {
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
        try processPreKeyBundle(
            bundle, for: address(remote), ourAddress: address(id),
            sessionStore: store, identityStore: store, context: context
        )
    }

    public func seal(_ bytes: Data, to peer: UUID) throws -> Packet {
        guard store.pins[peer] != nil else { throw EngineError.untrusted }
        let message = try signalEncrypt(
            message: bytes, for: address(peer), localAddress: address(id),
            sessionStore: store, identityStore: store, context: context
        )
        return Packet(kind: message.messageType.rawValue, bytes: message.serialize())
    }

    public func open(_ packet: Packet, from peer: UUID) throws -> Data {
        guard store.pins[peer] != nil else { throw EngineError.untrusted }
        do {
            switch CiphertextMessage.MessageType(rawValue: packet.kind) {
            case .preKey:
                return try signalDecryptPreKey(
                    message: parse { try PreKeySignalMessage(bytes: packet.bytes) },
                    from: address(peer), localAddress: address(id),
                    sessionStore: store, identityStore: store, preKeyStore: store,
                    signedPreKeyStore: store, kyberPreKeyStore: store, context: context
                )
            case .whisper:
                return try signalDecrypt(
                    message: parse { try SignalMessage(bytes: packet.bytes) }, from: address(peer), to: address(id),
                    sessionStore: store, identityStore: store, context: context
                )
            default:
                throw EngineError.unsupportedPacket
            }
        } catch let error as SignalError where error.isUnreadable {
            throw UnreadablePacket()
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

    func removePreKey(id: UInt32, context: StoreContext) {
        state.oneTime[id] = nil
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

    func markKyberPreKeyUsed(id: UInt32, signedPreKeyId: UInt32, baseKey: PublicKey, context: StoreContext) {
        // Each published bundle has its own single-use Kyber key.
        state.kyber[id] = nil
    }
}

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
    public mutating func forgetSession(with peer: UUID) { sessions[peer] = nil }
    public func hasSession(with peer: UUID) -> Bool { sessions[peer] != nil }
}
