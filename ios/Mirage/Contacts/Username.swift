import Foundation

/// What someone calls themselves. It travels sealed or inside a friend link, so the relay never learns it.
/// Two people can have the same one.
struct Username: Codable, Equatable, Sendable {
    static let maximumLength = 45
    /// For a name that came from someone else, or from a build without usernames. Anything they say
    /// themselves counts more.
    static let hearsay: Int64 = 1

    let name: String
    let at: Int64

    /// Phones that hear the same names in any order end up with the same one.
    static func newer(_ new: Self?, than old: Self?, now: Int64) -> Self? {
        // A clock far ahead must not make one name last forever.
        guard let new, new.at > 0, new.at <= now + 300_000, FriendLink.isValidName(new.name) else { return old }
        guard let old else { return new }
        return (new.at, new.name) > (old.at, old.name) ? new : old
    }
}

extension LocalState {
    /// The nickname that this phone gave them, or else what they call themselves.
    func name(of person: UUID) -> String? { friendNames?[person] ?? usernames?[person]?.name }

    var knownNames: [UUID: String] {
        (usernames ?? [:]).mapValues(\.name).merging(friendNames ?? [:]) { $1 }
    }

    mutating func setUsername(_ text: String, now: Int64) throws {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // It has to fit in a link.
        guard FriendLink.canCarry(name) else { throw Pairing.Failure.invalidInvite }
        guard username?.name != name else { return }
        username = Username(name: name, at: max(now, (username?.at ?? 0) + 1))
        tellUsername(to: contacts.keys)
    }

    /// What the owner of this phone calls them. Without one, their username shows.
    mutating func setNickname(_ text: String, for card: Card) throws {
        guard contacts[card.id]?.card == card else { throw Pairing.Failure.identityChanged }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.isEmpty || FriendLink.isValidName(name) else { throw Pairing.Failure.invalidInvite }
        if friendNames == nil { friendNames = [:] }
        friendNames?[card.id] = name.isEmpty || name == usernames?[card.id]?.name ? nil : name
    }

    /// Only what they said over their own connection may come here.
    mutating func adopt(_ username: Username?, from person: UUID, now: Int64) {
        guard let username, person != account?.card.id, contacts[person]?.changed == false,
              let newest = Username.newer(username, than: usernames?[person], now: now) else { return }
        if usernames == nil { usernames = [:] }
        usernames?[person] = newest
    }

    /// Something to call them by until they say it themselves.
    mutating func adopt(hearsay name: String?, for person: UUID) {
        guard let name, FriendLink.isValidName(name), person != account?.card.id, usernames?[person] == nil else { return }
        if usernames == nil { usernames = [:] }
        usernames?[person] = Username(name: name, at: Username.hearsay)
    }

    /// Each person hears it once, in the chat with them or in a group that the two share.
    mutating func tellUsername(to people: some Sequence<UUID>) {
        guard username != nil else { return }
        for person in Set(people) where person != account?.card.id {
            let shared = groups.values.filter { $0.active && canMessage(person, in: .group($0.roster.id)) }.map(\.roster.id)
            if contacts[person]?.canSend == true {
                tell(person, in: .direct(person)) { $0.tellsName = true }
            } else if let group = shared.min(by: { $0.uuidString < $1.uuidString }) {
                tell(person, in: .group(group)) { $0.tellsName = true }
            }
        }
    }
}

extension Pairing {
    func setUsername(_ name: String) async throws {
        try await vault.transaction { try $0.setUsername(name, now: Int64(Date().timeIntervalSince1970 * 1000)) }
    }
}
