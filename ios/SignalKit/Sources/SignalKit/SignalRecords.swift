import Foundation

/// A transaction's private Signal state. Persist only in the protected vault.
public struct SignalRecords: Codable, Sendable {
    var identity: Data?
    var registrationID: UInt32?
    var nextID: UInt32 = 1
    var signed: [UInt32: Data] = [:]
    var oneTime: [UInt32: Data] = [:]
    var kyber: [UInt32: Data] = [:]
    var sessions: [UUID: Data] = [:]

    public init() {}
}

public struct PublicBundle: Codable, Sendable, Equatable {
    public struct SignedKey: Codable, Sendable, Equatable {
        public let id: UInt32
        public let key: Data
        public let signature: Data
    }

    public let owner: String
    public let registrationID: UInt32
    public let identityKey: Data
    public let signed: SignedKey
    public let oneTimeID: UInt32
    public let oneTimeKey: Data
    public let kyber: SignedKey
}

public struct Packet: Codable, Sendable, Equatable {
    public let kind: UInt8
    public let bytes: Data

    public init(kind: UInt8, bytes: Data) {
        self.kind = kind
        self.bytes = bytes
    }
}
