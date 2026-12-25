import Foundation

/// A bundle that the relay gives to any number of people once it has no other left. So its keys stay here
/// through use, and this phone has to know by itself which first messages it has already accepted.
struct LastResort: Codable, Equatable, Sendable {
    let made: Int64
    /// As it was sent, until the relay has answered.
    var unanswered: PublicBundle?
    /// The relay took it, and has taken no newer one since.
    var isOffered = false
    /// When the relay took a newer one.
    var replaced: Int64?
    /// The base key of every first message that was accepted with it. Not by sender, as the relay can deliver
    /// the same message under another name. It goes only with the keys, or a repeat would be accepted again.
    var accepted: Set<Data> = []

    init(_ bundle: PublicBundle, made: Int64) {
        self.made = made
        unanswered = bundle
    }
}

extension SignalRecords {
    private static let day: Int64 = 86_400_000
    /// libsignal goes on sealing for someone who never answered for 30 days, and each of those messages names
    /// the bundle. The number is `MAX_UNACKNOWLEDGED_SESSION_AGE` in its consts.rs, which Swift can't read.
    private static let unansweredAge = 30 * day
    /// The last of them can wait on the relay for a day. The other day is to spare.
    private static let keptOnceReplaced = unansweredAge + 2 * day

    /// Unless other bundles went out since. Theirs are higher IDs, and the relay takes no lower one after them.
    var unansweredLastResort: PublicBundle? { lastResort?[nextID - 1]?.unanswered }

    /// The keys of a refused one stay, so a relay that refuses each gets no more than one a day. A time that is as
    /// far in the future comes from a clock that was wrong then.
    func needsLastResort(now: Int64) -> Bool {
        if let refused = lastResortRefused, abs(now - refused) < Self.day { return false }
        guard let offered = lastResort?.values.first(where: \.isOffered) else { return true }
        return abs(now - offered.made) >= 2 * Self.day
    }

    mutating func addLastResort(_ bundle: PublicBundle, now: Int64) {
        var known = lastResort ?? [:]
        // An earlier one that went unanswered isn't sent again. The relay may have it, so its keys stay.
        for id in known.keys { known[id]?.unanswered = nil }
        known[bundle.oneTimeID] = LastResort(bundle, made: now)
        lastResort = known
    }

    /// The relay has answered. It may have one that it refused all the same, from an earlier try whose answer was
    /// lost.
    public mutating func settleLastResort(_ bundle: PublicBundle, taken: Bool, now: Int64) {
        let id = bundle.oneTimeID
        guard var known = lastResort, let settled = known[id], settled.replaced == nil else { return }
        known[id]?.unanswered = nil
        lastResortRefused = taken ? nil : now
        if taken {
            known[id]?.isOffered = true
            // From now on the relay gives nobody an older one. Until then it may have, whatever it said to it.
            for older in known.keys where older < id {
                known[older]?.isOffered = false
                if known[older]?.replaced == nil { known[older]?.replaced = now }
            }
        }
        lastResort = known
    }

    /// By then nobody can get through with them.
    public mutating func dropReplacedLastResorts(now: Int64) {
        for (id, bundle) in lastResort ?? [:] {
            guard let replaced = bundle.replaced, now - replaced >= Self.keptOnceReplaced else { continue }
            lastResort?[id] = nil
            oneTime[id] = nil
            signed[id] = nil
            kyber[id] = nil
        }
    }
}
