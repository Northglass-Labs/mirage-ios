import Foundation

extension Story {
    /// How many answers or deletions one message carries. It has to stay below what a control may weigh.
    static let eventLimit = 100

    /// Someone who watched it, or gave it a heart.
    struct Viewer: Equatable, Sendable {
        let peer: UUID
        let watched: Date?
        let hearted: Bool
    }
}

extension LocalState {
    /// Something of a friend's story was on the screen.
    mutating func noteStorySeen(_ reference: ItemReference, now: Int64) {
        guard let story = story(reference), story.author != account?.card.id, story.expiresAt > now else { return }
        if story.seenAt == nil { stories[story.asset]?.seenAt = now }
        guard !storySettings.hidesViews, story.response?.watchedAt == nil else { return }
        answer(story, now: now) { $0.watchedAt = now }
    }

    /// Return false if the story has gone.
    @discardableResult
    mutating func setStoryHeart(_ hearted: Bool, on reference: ItemReference, now: Int64) -> Bool {
        guard let story = story(reference), story.author != account?.card.id, story.expiresAt > now, canWatch(story)
        else { return false }
        if story.hearted != hearted { answer(story, now: now) { $0.hearted = hearted } }
        return true
    }

    private mutating func answer(_ story: Story, now: Int64, change: (inout StoryResponse) -> Void) {
        var response = story.response ?? StoryResponse(message: story.message)
        change(&response)
        response.revision += 1
        stories[story.asset]?.response = response
        queueStoryEvent(to: story.author, now: now) { waiting in
            var responses: [StoryResponse] = []
            if case .storyResponses(let earlier) = waiting { responses = earlier.filter { $0.message != response.message } }
            return .storyResponses((responses + [response]).suffix(Story.eventLimit))
        }
    }

    mutating func changeStorySettings(_ change: (inout StorySettings) -> Void) {
        change(&storySettings)
        if storySettings.hidesViews { withholdViews() }
    }

    /// Views that still wait on this phone stay here.
    private mutating func withholdViews() {
        for (key, waiting) in pendingEvents ?? [:] {
            guard case .storyResponses(let responses) = waiting.kind,
                  responses.contains(where: { $0.watchedAt != nil }) else { continue }
            var kept: [StoryResponse] = []
            for var response in responses {
                let asset = story(ItemReference(author: waiting.peer, message: response.message))?.asset
                if response.watchedAt != nil {
                    // The first one says nothing else, so its author never has to hear of it.
                    guard response.revision > 1 else {
                        if let asset { stories[asset]?.response = nil }
                        continue
                    }
                    response.watchedAt = nil
                    response.revision += 1
                    if let asset { stories[asset]?.response = response }
                }
                kept.append(response)
            }
            pendingEvents?[key] = kept.isEmpty ? nil : PendingEvent(
                peer: waiting.peer, generation: waiting.generation, thread: waiting.thread, kind: .storyResponses(kept),
                deliveryID: UUID(), expiresAt: waiting.expiresAt, retry: waiting.retry)
        }
    }

    /// Takes your own story back from everyone who may have it.
    mutating func deleteStory(_ reference: ItemReference, now: Int64) {
        guard let story = story(reference), story.author == account?.card.id else { return }
        let started = videoOutbox[story.asset].map(\.submitted) ?? true
        if started {
            for peer in (story.recipients ?? [:]).keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                queueStoryEvent(to: peer, now: now) { waiting in
                    var messages: [UUID] = []
                    if case .storiesDeleted(let earlier) = waiting { messages = earlier.filter { $0 != story.message } }
                    return .storiesDeleted((messages + [story.message]).suffix(Story.eventLimit))
                }
            }
        }
        removeStory(story.asset, now: now)
    }

    /// What still waits for this person goes along, so that a whole story is one delivery.
    private mutating func queueStoryEvent(to peer: UUID, now: Int64, merge: (ChatEvent.Kind?) -> ChatEvent.Kind) {
        guard let generation = contacts[peer]?.suspensionGeneration else { return }
        let added = merge(nil), prefix = if case .storiesDeleted = added { "unstory/" } else { "story/" }
        let key = prefix + peer.relayID, waiting = pendingEvents?[key]
        let current = waiting?.generation == generation ? waiting : nil
        var events = pendingEvents ?? [:]
        events[key] = PendingEvent(peer: peer, generation: generation, thread: .direct(peer), kind: merge(current?.kind),
                                   deliveryID: UUID(), expiresAt: now + Snap.lifetimeMilliseconds, retry: current?.retry)
        pendingEvents = events
    }

    /// Only friends who were sent the story can answer it.
    mutating func acceptStoryResponses(_ responses: [StoryResponse], from peer: UUID, now: Int64) {
        guard let me = account?.card.id else { return }
        for var response in responses.prefix(Story.eventLimit) {
            guard let story = story(ItemReference(author: me, message: response.message)), story.recipients?[peer] != nil,
                  response.revision > story.responses?[peer]?.revision ?? 0 else { continue }
            // Their clock may be wrong. It was in between, whatever it says.
            response.watchedAt = response.watchedAt.map { min(max($0, story.issuedAt), max(now, story.issuedAt)) }
            stories[story.asset]?.responses = (story.responses ?? [:]).merging([peer: response]) { _, new in new }
        }
    }

    mutating func acceptStoryDeletion(_ messages: [UUID], from peer: UUID, now: Int64) {
        for message in messages.prefix(Story.eventLimit) {
            // A copy that is still on its way must not appear after this.
            let key = Receipt.message(sender: peer, id: message), end = now + Snap.lifetimeMilliseconds + 300_000
            receipts[key] = max(receipts[key] ?? 0, end)
            if let story = story(ItemReference(author: peer, message: message)) { removeStory(story.asset, now: now) }
        }
    }

    /// The newest first. Those who hide their own views see only hearts, and no times.
    func viewers(of story: Story) -> [Story.Viewer] {
        (story.responses ?? [:]).compactMap { peer, response in
            let watched = storySettings.hidesViews ? nil : response.watchedAt
            guard watched != nil || response.hearted else { return nil }
            return Story.Viewer(peer: peer, watched: watched.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                                hearted: response.hearted)
        }.sorted {
            let left = $0.watched ?? .distantFuture, right = $1.watched ?? .distantFuture
            return left == right ? $0.peer.uuidString < $1.peer.uuidString : left > right
        }
    }
}
