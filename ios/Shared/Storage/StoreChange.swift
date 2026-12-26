import Foundation
import SignalKit
import Synchronization

/// What one commit changed, or one read of another process's commits.
struct StoreChange: Sendable, Equatable {
    /// A message of theirs was added, changed or removed.
    var chats: Set<ConversationID> = []
    /// Who is on this phone, what they are called, what they ask, and whether this phone can write to them.
    var people = false
    var groups = false
    /// Your own, your friends', and who gets the next one.
    var stories = false
    /// The number that the Chats tab counts as new may be another one. It is never another one without this.
    var unread = false
    /// Anything else that a screen shows.
    var rest = false

    var isEmpty: Bool { self == StoreChange() }

    mutating func formUnion(_ other: StoreChange) {
        chats.formUnion(other.chats)
        people = people || other.people
        groups = groups || other.groups
        stories = stories || other.stories
        unread = unread || other.unread
        rest = rest || other.rest
    }
}

extension StoreChange {
    enum Subject { case account, sessions, contacts, history, people, groups, stories, rest, nothing }

    /// What each stored property is about, by its name in `LocalState.places`. Nothing shows the last ones by themselves:
    /// where they matter on a screen, a message, a person, a group or a story changes with them.
    static let subjects: [String: Subject] = [
        "account": .account, "records": .sessions, "contacts": .contacts, "history": .history,
        "username": .people, "usernames": .people, "friendNames": .people, "friendRequestName": .people,
        "friendInvites": .people, "pendingFriendRequests": .people, "friendWaits": .people, "friendDeliveries": .people,
        "groupRecords": .groups, "groupCapacity": .groups, "pendingGroupChanges": .groups,
        "storyItems": .stories, "storyChoices": .stories, "storyPeers": .stories,
        // The second has how far an upload is.
        "defaultReaction": .rest, "pendingVideos": .rest,
        "cameraRollExplained": .nothing, "videoQuality": .nothing, "relayAddress": .nothing, "friendScanCursor": .nothing,
        "pendingGroupSends": .nothing, "inbox": .nothing, "pendingOpens": .nothing, "pendingEvents": .nothing,
        "heldEvents": .nothing, "pendingMarks": .nothing, "heldMarks": .nothing, "sentRecords": .nothing,
        "reactionChats": .nothing, "statuses": .nothing, "removedFriends": .nothing, "silenced": .nothing, "mutedStrangers": .nothing,
        "typedText": .nothing, "keptShot": .nothing, "build7Peers": .nothing, "receipts": .nothing, "attachmentIDs": .nothing, "committedVideos": .nothing,
        "partialVideos": .nothing, "videoCopies": .nothing, "incomingVideos": .nothing, "rejectedVideos": .nothing,
        "cancelledUploads": .nothing
    ]

    init(from old: LocalState, to new: LocalState) {
        for place in LocalState.places where place.differs(old, new) {
            switch Self.subjects[place.name] {
            case .account: noteAccount(old.account, new.account)
            case .sessions: noteSessions(old, new)
            case .contacts: noteContacts(old.contacts, new.contacts)
            case .history: noteHistory(old.history, new.history)
            case .people: people = true
            case .groups:
                groups = true
                // Messages in a group are only shown and counted while this phone belongs to it.
                unread = true
            case .stories: stories = true
            case .nothing: break
            // A property that nobody has decided about is better shown once too often.
            case .rest, nil: rest = true
            }
        }
    }

    private mutating func noteAccount(_ old: Account?, _ new: Account?) {
        guard old?.card != new?.card || old?.enrollmentPending != new?.enrollmentPending else { return }
        people = true
        unread = true
    }

    /// Whom this phone can write to is only in the sessions. Signal gives up on one that nobody has answered after a
    /// while. One that was answered lasts, so whatever else happens in it changes nothing.
    private mutating func noteSessions(_ old: LocalState, _ new: LocalState) {
        func lasts(_ peer: UUID, _ state: LocalState) -> Bool {
            state.records.canSeal(for: peer, now: Int64(Date.distantFuture.timeIntervalSince1970 * 1000))
        }
        people = people || new.contacts.keys.contains { peer in
            old.records.sessionDigest(with: peer) != new.records.sessionDigest(with: peer)
                && !(lasts(peer, old) && lasts(peer, new))
        }
    }

    /// What waits to be sent to someone is in their contact, and no screen shows it there.
    private mutating func noteContacts(_ old: [UUID: Contact], _ new: [UUID: Contact]) {
        func shown(_ contact: Contact?) -> Contact? {
            var contact = contact
            contact?.outbox = []
            contact?.overtaken = nil
            contact?.retry = nil
            return contact
        }
        guard Set(old.keys).union(new.keys).contains(where: { old[$0] != new[$0] && shown(old[$0]) != shown(new[$0]) })
        else { return }
        people = true
        // What someone wrote is only shown while this phone knows and trusts them.
        unread = true
    }

    private mutating func noteHistory(_ old: [UUID: ChatItem], _ new: [UUID: ChatItem]) {
        for (id, item) in new where old[id] != item { note(old[id], item) }
        for (id, item) in old where new[id] == nil { note(item, nil) }
    }

    private mutating func note(_ old: ChatItem?, _ new: ChatItem?) {
        for item in [old, new].compactMap(\.self) {
            chats.insert(item.conversation)
            unread = unread || item.isUnread
        }
    }
}

/// Everyone who follows a vault. They are told in the order of its commits.
final class StoreListeners: Sendable {
    private let all = Mutex<[UUID: AsyncStream<StoreChange>.Continuation]>([:])

    deinit {
        for listener in all.withLock({ Array($0.values) }) { listener.finish() }
    }

    func add() -> AsyncStream<StoreChange> {
        let (changes, listener) = AsyncStream<StoreChange>.makeStream(), id = UUID()
        listener.onTermination = { [weak self] _ in self?.all.withLock { $0[id] = nil } }
        all.withLock { $0[id] = listener }
        return changes
    }

    func tell(from old: LocalState, to new: LocalState) {
        let listeners = all.withLock { Array($0.values) }
        guard !listeners.isEmpty else { return }
        let change = StoreChange(from: old, to: new)
        guard !change.isEmpty else { return }
        for listener in listeners { listener.yield(change) }
    }
}

extension Vault {
    /// Every change from now on, to each caller of this. It ends with the vault.
    nonisolated func changes() -> AsyncStream<StoreChange> { listeners.add() }
}
