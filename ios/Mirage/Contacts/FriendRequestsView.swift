import SwiftUI

struct FriendRequests: Sendable {
    // A review is identified solely by the invitation issued on this phone.
    // The peer's wire ID must never become a row key or an action argument.
    struct Review: Sendable {
        let reviewID: UUID
        let peer: UUID
        let invite: FriendInvite
        let name: String
        /// Tells them apart from anyone else with the same name on this phone.
        let suffix: String?
        /// The group they asked from, if it wasn't with a link. Empty once this phone has left it.
        let group: String?

        var origin: String {
            if let group { return group.isEmpty ? "From a group you shared" : "From \(group)" }
            return invite.label.map { "Your note: \($0)" } ?? "Used your link from \(invite.issued)"
        }
    }

    let invites: [FriendInvite]
    let incoming: [Review]
    let outgoing: [PendingFriendRequest]
    /// People who aren't friends yet have a name here too.
    let names: [UUID: String]

    var isEmpty: Bool { incoming.isEmpty && outgoing.isEmpty }
    /// Who could say yes, with what to call them.
    var asked: [UUID: String] {
        Dictionary(outgoing.map { ($0.issuer.id, names[$0.issuer.id] ?? "Mirage") }) { first, _ in first }
    }

    init(_ state: LocalState) {
        names = state.knownNames
        invites = (state.friendInvites ?? [:]).values.filter { $0.group == nil }.sorted { $0.issuedAt > $1.issuedAt }
        let requests = (state.pendingFriendRequests ?? [:]).values.sorted { $0.issuedAt > $1.issuedAt }
        func same(_ one: String, _ other: String) -> Bool {
            one.compare(other, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }
        incoming = requests.compactMap { [names] request in
            guard let id = request.reviewID, let invite = state.friendInvites?[id] else { return nil }
            let peer = request.requester.id, group = request.group.map { state.groups[$0]?.title ?? "" }
            // In a group they already have a name on this phone.
            let name = group == nil ? request.name : state.name(of: peer) ?? request.name
            // Someone new must not pass for a friend, or for another who asks.
            var others = names
            for other in requests where other.reviewID != nil && !same(others[other.requester.id] ?? "", name) {
                others[other.requester.id] = other.name
            }
            others[peer] = nil
            guard others.values.contains(where: { same($0, name) })
            else { return Review(reviewID: id, peer: peer, invite: invite, name: name, suffix: nil, group: group) }
            var length = 6
            while others.keys.contains(where: { $0.uuidString.prefix(length) == peer.uuidString.prefix(length) }) { length += 1 }
            return Review(reviewID: id, peer: peer, invite: invite, name: name, suffix: String(peer.uuidString.prefix(length)), group: group)
        }
        outgoing = requests.filter { $0.reviewID == nil }
    }

    func awaitingApproval(_ link: FriendLink) -> Bool {
        outgoing.contains { $0.issuer == link.issuer && $0.challengeDigest == link.challengeDigest }
    }
}

struct FriendRequestsView: View {
    @Environment(Session.self) private var session
    let requests: FriendRequests
    @State private var busy = false
    @State private var deciding: UUID?
    @Environment(\.dynamicTypeSize) private var textSize

    /// Sections for the list of chats.
    var body: some View {
        Section {
            // Before the buttons, so nobody approves without having seen it.
            if requests.incoming.contains(where: { $0.group == nil }) {
                Text("Anyone who has your link can ask, with any name. If unsure, check in the chat where you sent it.")
                    .font(.footnote).foregroundStyle(Color.muted)
                    .listRowSeparator(.hidden)
            }
            ForEach(requests.incoming, id: \.reviewID) { review in
                VStack(alignment: .leading, spacing: 12) {
                    person(review.name, bold: true) {
                        if let suffix = review.suffix { Text("Account · \(suffix)") }
                        Text(review.origin)
                    }
                    let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
                    layout { actions(review) }
                    .buttonBorderShape(.capsule)
                    .disabled(busy)
                }
                .padding(.vertical, 6)
            }
            ForEach(requests.outgoing) { request in
                let id = request.issuer.id
                person(session.friend(id)?.name ?? requests.names[id] ?? "Account · \(id.uuidString.prefix(6))") {
                    Text("Request sent – pending approval")
                }
            }
        } header: {
            Text("Friend Requests")
        }
        .listRowBackground(Color.clear)
    }

    private func person(_ name: String, bold: Bool = false, @ViewBuilder details: () -> some View) -> some View {
        HStack(spacing: 12) {
            Initials(name: name)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(bold ? .title3.bold() : .headline)
                Group { details() }.font(.subheadline).foregroundStyle(Color.muted)
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func actions(_ review: FriendRequests.Review) -> some View {
        let label = [review.name, review.suffix].compactMap(\.self).joined(separator: " · ")
        Button { decide(review.reviewID, approve: false) } label: {
            Text("Decline").frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.bordered).tint(.secondary).foregroundStyle(.primary)
        .accessibilityValue(label)
        .accessibilityHint(review.group == nil ? "Declining uses up this link" : "They aren’t told")
        Button { decide(review.reviewID, approve: true) } label: {
            Group {
                if deciding == review.reviewID { ProgressView().accessibilityLabel("Approving") }
                else { Text("Approve") }
            }
            .frame(maxWidth: .infinity, minHeight: 30)
            .foregroundStyle(busy ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.onGlow))
        }
        .buttonStyle(.borderedProminent).tint(.glow)
        .fontWeight(.semibold)
        .accessibilityValue(label)
    }

    private func decide(_ reviewID: UUID, approve: Bool) {
        guard session.active, !busy else { return }
        busy = true
        deciding = approve ? reviewID : nil
        session.work {
            defer { (busy, deciding) = (false, nil) }
            do {
                try await session.pairing.decide(reviewID, approve: approve)
                await session.apply(StoreChange(people: true))
            } catch {
                session.alert = "Couldn’t update this request. It may have expired."
                await session.refresh()
            }
            session.sync()
        }
    }
}
