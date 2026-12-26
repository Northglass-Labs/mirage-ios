import Foundation

/// What an account's newest app accepts. Each version includes the ones below it.
enum Capability: Int, Codable, Sendable {
    case video = 1
    /// 1080p at 30 fps, clips past a minute or 64 parts, and new encrypted payloads.
    case build7 = 2
    case stories = 3
}

extension VideoMetadata {
    var capability: Capability { quality == .hd30 || !marks.isEmpty ? .build7 : .video }
}

private struct CapabilityQuery: Encodable { let version: Int; let ids: [String] }

extension Relay {
    /// Fails unless the relay knows this version and records it for this account.
    func advertise(_ level: Capability) async throws {
        _ = try await post(.videoCapability, CapabilityQuery(version: level.rawValue, ids: []), as: Empty.self)
    }

    /// Every request also advertises `level` for this account. Pass no peers to only advertise.
    func supporting(_ peers: [UUID], _ level: Capability) async throws -> Set<UUID> {
        struct Reply: Decodable { let supported: [String]? }
        guard Set(peers).count == peers.count else { throw Failure.invalidResponse }
        var found = Set<UUID>()
        var rest = peers[...]
        repeat {
            let batch = rest.prefix(16)
            rest = rest.dropFirst(batch.count)
            do {
                let query = CapabilityQuery(version: level.rawValue, ids: batch.map(\.relayID))
                let supported = Set(try await post(.videoCapability, query, as: Reply.self).supported ?? [])
                found.formUnion(batch.filter { supported.contains($0.relayID) })
            } catch Failure.status(404) {
                return []
            } catch Failure.status(400) where level != .video {
                // An older relay. Friends can still send what it knows if they see an earlier version.
                _ = try await supporting([], level == .stories ? .build7 : .video)
                return []
            }
        } while !rest.isEmpty
        return found
    }

    func videoSupport(_ peers: [UUID], needs level: Capability) async throws -> Bool {
        try await supporting(peers, level) == Set(peers)
    }
}

extension Exchange {
    /// Advertise this version and remember who else has it. Nobody loses a version,
    /// so ask again only about the others, and at once about someone new.
    func syncCapabilities(account: Account, clock: SyncTime) async throws {
        let (friends, unknown) = try await vault.inspect { state, _ in
            try state.requireCurrentAccount(account)
            return (state.friendsWithoutStories, state.peersWithoutBuild7)
        }
        let asking = Asked(account, about: Set(friends + unknown), at: clock.milliseconds, published: tally.value)
        guard asking.isDue(since: capabilitiesAsked) else { return }
        let client = relay.authenticated(account)
        let newest = try await client.supporting(friends, .stories)
        let rest = unknown.filter { !newest.contains($0) }
        let found = rest.isEmpty ? newest : try await client.supporting(rest, .build7).union(newest)
        if !found.isEmpty {
            try await vault.transaction { state in
                try state.requireCurrentAccount(account)
                state.build7Peers = (state.build7Peers ?? []).union(found)
                if !newest.isEmpty { state.storyPeers = (state.storyPeers ?? []).union(newest) }
            }
        }
        // An answer that couldn't be stored is lost, so ask again then.
        capabilitiesAsked = asking
    }
}

private extension LocalState {
    // Nobody else ever gets a story.
    var friendsWithoutStories: [UUID] {
        contacts.values.filter { $0.isFriend && !$0.changed }.map(\.card.id).filter { storyPeers?.contains($0) != true }
            .sorted { $0.uuidString < $1.uuidString }
    }

    // Group members are not always friends.
    var peersWithoutBuild7: [UUID] {
        var peers = Set(contacts.values.filter(\.isFriend).map(\.card.id))
        for group in groups.values where group.active { peers.formUnion(group.roster.members.map(\.id)) }
        if let account { peers.remove(account.card.id) }
        return peers.subtracting(build7Peers ?? []).filter { contacts[$0]?.changed != true }
            .sorted { $0.uuidString < $1.uuidString }
    }
}
