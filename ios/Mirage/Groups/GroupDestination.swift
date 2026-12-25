import Foundation

// An on-screen review binds the labels, membership periods, trust and timer.
// Access is revoked synchronously by the vault, even if a suspended contact
// has already been verified again by the time the next refresh arrives.
struct GroupDestination: Identifiable, Sendable {
    let title: String
    let emoji: String?
    let details: GroupDetails
    let access: ViewingAccess
    let timerAudience: GroupAudience?
    let changingTimer: Bool
    private let authorized: Bool

    var roster: GroupAudience { details.roster }
    var id: UUID { roster.id }
    var recipients: [GroupDetails.Person] { details.members.filter { !$0.isMe } }
    var count: String { recipients.count == 1 ? "1 recipient" : "\(recipients.count) recipients" }
    var canSend: Bool { authorized && access.isValid && !changingTimer }

    init?(_ id: UUID, state: LocalState, vault: isolated Vault, now: Date) {
        let now = Int64(now.timeIntervalSince1970 * 1000)
        guard let group = state.groups[id], let details = GroupDetails(id, state: state) else { return nil }
        self.details = details
        title = group.title
        emoji = group.emoji
        access = vault.viewingAccess(for: .group(id))
        authorized = (try? state.audience(for: id, now: now)) == details.roster
        changingTimer = group.proposedPolicy != nil
        timerAudience = changingTimer ? nil : try? state.timerAudience(for: id, now: now).audience
    }

    var timerLabel: String {
        if changingTimer { return "Updating…" }
        if roster.unavailablePolicy != nil { return timerAudience == nil ? "Unavailable" : "Set timer" }
        return roster.policy.duration.label
    }

    func change(since reviewed: Self) -> String? {
        if id != reviewed.id || roster.revision != reviewed.roster.revision || roster.members != reviewed.roster.members ||
            recipients.map(\.name) != reviewed.recipients.map(\.name) {
            return "Group members changed"
        }
        if access !== reviewed.access || !access.isValid { return "This group changed" }
        if roster != reviewed.roster { return "Chat timer changed" }
        return nil
    }
}
