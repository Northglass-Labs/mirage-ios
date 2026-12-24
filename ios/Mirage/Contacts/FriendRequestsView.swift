import SwiftUI

struct FriendRequests: Sendable {
    // A review is identified solely by the invitation issued on this phone.
    // The peer's wire ID must never become a row key or an action argument.
    struct Review: Sendable {
        let reviewID: UUID
        let invite: FriendInvite
        let name: String
        let suffix: String
    }

    let invites: [FriendInvite]
    let incoming: [Review]
    let outgoing: [PendingFriendRequest]
    let confirming: [FriendWait]
    let suggestedName: String
    /// People who aren't friends yet have a name here once their request is approved.
    let names: [UUID: String]

    var isEmpty: Bool { incoming.isEmpty && outgoing.isEmpty && confirming.isEmpty }

    init(_ state: LocalState) {
        suggestedName = state.friendRequestName ?? ""
        names = state.friendNames ?? [:]
        invites = (state.friendInvites ?? [:]).values.sorted { $0.issuedAt > $1.issuedAt }
        let requests = (state.pendingFriendRequests ?? [:]).values.sorted { $0.issuedAt > $1.issuedAt }
        incoming = requests.compactMap { request in
            guard let id = request.reviewID, let invite = state.friendInvites?[id] else { return nil }
            let peer = request.requester.id
            var length = 6
            while requests.contains(where: {
                $0.requester.id != peer && $0.requester.id.uuidString.prefix(length) == peer.uuidString.prefix(length)
            }) { length += 1 }
            return Review(reviewID: id, invite: invite, name: request.name, suffix: String(peer.uuidString.prefix(length)))
        }
        outgoing = requests.filter { $0.reviewID == nil }
        confirming = (state.friendWaits ?? [:]).values.filter { $0.acceptanceID != nil }
            .sorted { $0.expiresAt < $1.expiresAt }
    }

    /// The name this person used before comes first. Otherwise it is what their friend calls them.
    func startingName(for link: FriendLink?) -> String {
        suggestedName.isEmpty ? link?.name ?? "" : suggestedName
    }

    func awaitingApproval(_ link: FriendLink) -> Bool {
        outgoing.contains { $0.issuer == link.issuer && $0.challengeDigest == link.challengeDigest }
    }
}

struct FriendRequestsView: View {
    @Environment(Session.self) private var session
    let requests: FriendRequests
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Friend requests").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if !requests.incoming.isEmpty {
                Text("Names are self-reported. Anyone with a forwarded link can ask to connect. If unsure, check in the original chat.")
                    .font(.subheadline).foregroundStyle(Color.muted)
                ForEach(requests.incoming, id: \.reviewID) { review in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(review.name).font(.title2.bold())
                        Text("Account · \(review.suffix)").font(.subheadline).foregroundStyle(Color.glow)
                        Divider()
                        InviteDetails(invite: review.invite)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) { actions(review) }
                            VStack { actions(review) }
                        }
                        .disabled(busy)
                    }
                    .padding(16)
                    .background(Color.lagoon.opacity(0.52), in: .rect(cornerRadius: 22))
                }
            }
            ForEach(requests.outgoing) { request in
                waiting("Waiting for approval", peer: request.issuer.id)
            }
            ForEach(requests.confirming, id: \.acceptanceID) { wait in
                waiting("Finishing connection", peer: wait.peer.id)
            }
            Divider()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    @ViewBuilder private func actions(_ review: FriendRequests.Review) -> some View {
        let label = "\(review.name) · \(review.suffix)"
        Button("Approve") { decide(review.reviewID, approve: true) }
            .buttonStyle(PrimaryAction()).accessibilityValue(label)
        Button("Decline", role: .destructive) { decide(review.reviewID, approve: false) }
            .foregroundStyle(Color.blush)
            .frame(maxWidth: .infinity, minHeight: 44).accessibilityValue(label)
            .accessibilityHint("Declining uses up this link")
    }

    private func waiting(_ title: String, peer: UUID) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Label(session.friend(peer)?.name ?? requests.names[peer] ?? "Account · \(peer.uuidString.prefix(6))", systemImage: "clock")
                .font(.subheadline).foregroundStyle(Color.muted)
        }
    }

    private func decide(_ reviewID: UUID, approve: Bool) {
        guard session.active, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await session.pairing.decide(reviewID, approve: approve) }
            catch { session.alert = "Couldn’t update this request. Check that the link is still available." }
            await session.refresh()
            session.sync()
        }
    }
}
