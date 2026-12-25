import Foundation

/// A transaction's private Signal state. Persist only in the protected vault.
public struct SignalRecords: Codable, Equatable, Sendable {
    var identity: Data?
    var registrationID: UInt32?
    var nextID: UInt32 = 1
    var signed: [UInt32: Data] = [:]
    var oneTime: [UInt32: Data] = [:]
    var kyber: [UInt32: Data] = [:]
    var sessions: [UUID: Data] = [:]
    /// The records that claims have replaced, newest first. The other side may still write on any of them, or go back
    /// to one: a first message of ours that arrives late takes them there. Nothing shows when that is over, so only
    /// `forgetSession` and `limitSetAside` delete them. Vaults from before Build 14 have none.
    var setAside: [UUID: [Data]]?
    /// By their IDs. Their keys are above, with the others. Vaults from before Build 14 have none.
    var lastResort: [UInt32: LastResort]?
    /// When the relay last refused one.
    var lastResortRefused: Int64?

    public init() {}

    // Every bundle has three keys under one ID, and Signal spends the other two on the first
    // message. That message needs all three, and the session needs none of them afterwards. A last-resort
    // bundle is never spent.
    mutating func dropSpentPrekeys() {
        signed = signed.filter { id, _ in
            oneTime[id] != nil || kyber[id] != nil || lastResort?[id] != nil
        }
    }

    /// Someone who never answers leaves one record behind in 30 days, so 36 are three years of that. They take 2 to 20
    /// KB each. But someone with a changed app can make this phone claim three times a day, and make the records large.
    /// Then their oldest sessions go, and nobody else's.
    mutating func limitSetAside(for peer: UUID) {
        guard let records = setAside?[peer] else { return }
        var bytes = 0
        setAside?[peer] = Array(records.prefix(36).prefix {
            bytes += $0.count
            return bytes <= 1_048_576
        })
    }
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
