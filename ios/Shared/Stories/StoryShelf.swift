import Foundation

/// What the Stories page and Chats show. It has no keys and nothing that has ended.
struct StoryShelf: Sendable {
    struct Item: Identifiable, Equatable, Sendable {
        enum Delivery: Sendable { case sending, sent, failed }

        let id: ItemReference
        let posted: Date
        let ends: Date
        let isPhoto: Bool
        let preview: Data
        let seen: Bool
        let hearted: Bool
        /// Only on your own.
        let delivery: Delivery
        let viewers: [Story.Viewer]
    }

    /// One person's stories, the oldest first. Never empty.
    struct Reel: Identifiable, Equatable, Sendable {
        let author: UUID
        let items: [Item]
        var id: UUID { author }
        var unseen: Int { items.count { !$0.seen } }
        /// Where watching starts.
        var start: Int { items.firstIndex { !$0.seen } ?? 0 }
        var cover: Item { items[start] }
        var latest: Item { items[items.count - 1] }
    }

    /// Someone who could get your next story.
    struct Reader: Identifiable, Equatable, Sendable {
        let id: UUID
        let access: StoryAccess
    }

    private(set) var mine: Reel?
    /// Those with something new first, then the latest.
    private(set) var friends: [Reel]
    let readers: [Reader]
    let settings: StorySettings

    init(_ state: LocalState, now: Date) {
        let me = state.account?.card.id
        var reels: [UUID: [Story]] = [:]
        for story in state.stories.values where story.ends > now && state.canWatch(story) {
            reels[story.author, default: []].append(story)
        }
        let all = reels.map { author, stories in
            Reel(author: author, items: stories.sorted {
                ($0.issuedAt, $0.message.uuidString) < ($1.issuedAt, $1.message.uuidString)
            }.map { story in
                Item(id: story.reference, posted: story.posted, ends: story.ends, isPhoto: story.isPhoto,
                     preview: story.content.preview, seen: author == me || story.seenAt != nil, hearted: story.hearted,
                     delivery: Self.delivery(of: story), viewers: state.viewers(of: story))
            })
        }
        mine = all.first { $0.author == me }
        friends = all.filter { $0.author != me }.sorted {
            let left = $0.unseen > 0, right = $1.unseen > 0
            if left != right { return left }
            let first = $0.latest.posted, second = $1.latest.posted
            return first == second ? $0.author.uuidString < $1.author.uuidString : first > second
        }
        readers = state.contacts.values.compactMap { contact in
            state.storyAccess(for: contact, now: Int64(now.timeIntervalSince1970 * 1000)).map {
                Reader(id: contact.card.id, access: $0)
            }
        }
        settings = state.storySettings
    }

    /// Takes away what has ended since this was read.
    mutating func dropEnded(at now: Date) {
        func rest(of reel: Reel) -> Reel? {
            let items = reel.items.filter { $0.ends > now }
            return items.isEmpty ? nil : Reel(author: reel.author, items: items)
        }
        mine = mine.flatMap(rest)
        friends = friends.compactMap(rest)
    }

    private static func delivery(of story: Story) -> Item.Delivery {
        guard let statuses = story.recipients?.values else { return .sent }
        if statuses.contains(.sent) { return .sent }
        return statuses.contains(.queued) ? .sending : .failed
    }

    var hasNew: Bool { friends.contains { $0.unseen > 0 } }

    func reel(of author: UUID) -> Reel? { mine?.author == author ? mine : friends.first { $0.author == author } }

    /// For the circle in Chats.
    func news(from friend: UUID) -> Reel? {
        settings.hidesInChats ? nil : friends.first { $0.author == friend && $0.unseen > 0 }
    }

    /// How many friends the next story goes to. `StoryAccess` decides, here and when it is queued.
    var audience: Int { readers.count { $0.access == .included } }
    var excluded: Int { readers.count { $0.access == .excluded } }

    /// Everyone who saw any of your stories, and everyone who liked one.
    var views: Int { people { $0.watched != nil } }
    var hearts: Int { people(\.hearted) }

    private func people(_ matches: (Story.Viewer) -> Bool) -> Int {
        Set((mine?.items ?? []).flatMap(\.viewers).filter(matches).map(\.peer)).count
    }
}
