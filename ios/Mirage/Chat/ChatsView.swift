import SwiftUI

private enum Chat: Identifiable {
    case friend(Friend, ChatActivity?)
    case group(GroupSummary)

    var id: ConversationID {
        switch self {
        case .friend(let friend, _): .direct(friend.id)
        case .group(let group): .group(group.id)
        }
    }

    var activity: ChatActivity? {
        switch self {
        case .friend(_, let activity): activity
        case .group(let group): group.activity
        }
    }

    var name: String {
        switch self {
        case .friend(let friend, _): friend.name
        case .group(let group): group.title
        }
    }
}

struct ChatsView: View {
    @Environment(Session.self) private var session

    private var chats: [Chat] {
        let inbox = session.inbox
        let direct = inbox.friends.map { Chat.friend($0, inbox.activity[$0.id]) }
        return (direct + inbox.groups.map(Chat.group)).sorted {
            let left = $0.activity?.sent ?? .distantPast, right = $1.activity?.sent ?? .distantPast
            if left != right { return left > right }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    heading
                    Spacer(minLength: 4)
                    actions
                }
                VStack(alignment: .leading, spacing: 10) {
                    heading
                    ViewThatFits(in: .horizontal) {
                        HStack { actions }
                        VStack(alignment: .leading) { actions }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)

            if session.offline {
                Label("Sync interrupted. Retrying automatically.", systemImage: "arrow.clockwise")
                    .font(.footnote).foregroundStyle(Color.muted).padding(.horizontal)
            }
            let rows = chats
            ScrollView {
                TimelineView(.periodic(from: .now, by: 60)) { clock in
                    LazyVStack(spacing: 0) {
                        if !session.inbox.requests.isEmpty {
                            FriendRequestsView(requests: session.inbox.requests)
                        }
                        ForEach(session.inbox.creatingGroups, id: \.self) { title in
                            Label("Creating \(title)…", systemImage: "clock").padding(.vertical)
                        }
                        ForEach(rows) { chat in
                            ChatRow(chat: chat, now: clock.date)
                            Divider().padding(.leading, 68).accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .refreshable { session.sync() }
            .overlay {
                if rows.isEmpty && session.inbox.creatingGroups.isEmpty && session.inbox.requests.isEmpty {
                    ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right",
                        description: Text("Add a friend to start sharing messages and photos."))
                }
            }
        }
    }

    private var heading: some View {
        Text("Chats").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var actions: some View {
        Button { session.path.append(.newGroup) } label: {
            Label("New group", systemImage: "person.2.badge.plus")
                .labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .semibold)).foregroundStyle(Color.glow)
                .frame(width: 44, height: 44)
                .background(Color.lagoon, in: Circle())
                .contentShape(Rectangle())
        }
        Button { session.path.append(.add) } label: {
            Label("Add friend", systemImage: "person.badge.plus")
                .font(.subheadline.bold()).foregroundStyle(Color.ink)
                .padding(.horizontal, 10).frame(minHeight: 44)
                .background(Color.glow, in: Capsule())
        }
        .accessibilityLabel("Add a friend")
    }
}

private struct ChatRow: View {
    @Environment(Session.self) private var session
    let chat: Chat
    let now: Date

    private var friend: Friend? {
        if case .friend(let friend, _) = chat { return friend }
        return nil
    }
    private var activity: ChatActivity? { chat.activity }
    private var unread: Int { activity?.unread ?? 0 }
    private var state: String {
        switch chat {
        case .friend(let friend, _): return friend.state
        case .group(let group):
            guard group.active else { return "Archived group" }
            if let pending = group.pending { return pending.label }
            if !group.missingChecks.isEmpty { return "Verification needed" }
            return "\(group.memberCount) members"
        }
    }
    private var status: String { activity?.label ?? state }
    private var icon: String {
        if let friend {
            if friend.changed { return "exclamationmark.shield" }
            guard friend.canSend else { return friend.waiting ? "clock" : "shield" }
            if activity == nil && !friend.verified { return "person.2" }
        } else if activity == nil { return "person.2" }
        switch activity?.kind {
        case .newSnap: return "camera.fill"
        case .newMessage: return "bubble.left.fill"
        case .photoSent, .messageSent: return "arrow.up.right"
        case .photoReceived: return "camera"
        case .messageReceived: return "bubble.left"
        case .timer: return "timer"
        case .failed: return "exclamationmark.circle"
        case .queued, .partial: return "clock"
        case nil: return "checkmark.shield"
        }
    }

    private var description: String {
        var parts = [status]
        if unread > 0 { parts.append("\(unread) unread") }
        if let activity {
            parts.append(activity.sent.formatted(.relative(presentation: .named)))
            parts.append(state)
        }
        if friend == nil { parts.append("Group chat") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if let friend, !friend.canSend { session.path.append(.verify(friend.id)) }
                else { session.path.append(.conversation(chat.id)) }
            } label: {
                HStack(spacing: 14) {
                    if let friend {
                        Initials(name: friend.name, highlighted: unread > 0)
                    } else {
                        GroupIcon(highlighted: unread > 0)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(chat.name)
                                .font(.headline.weight(unread > 0 ? .bold : .semibold))
                                .lineLimit(2)
                            if unread > 0 {
                                Text("\(unread)").font(.caption.bold()).monospacedDigit()
                                    .padding(.horizontal, 5).frame(minWidth: 19, minHeight: 19)
                                    .background(Color.glow, in: Capsule()).foregroundStyle(Color.ink)
                            }
                        }
                        HStack(spacing: 5) {
                            Image(systemName: icon).font(.caption.weight(.semibold))
                            Text(status).fontWeight(unread > 0 ? .semibold : .regular)
                            if let activity {
                                Text("·")
                                Text(relativeTime(activity.sent)).monospacedDigit()
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(friend?.changed == true || activity?.kind == .failed ? .orange :
                                            unread > 0 ? Color.glow : .muted)
                    }
                    Spacer(minLength: 0)
                    if friend?.canSend != true {
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(Color.muted)
                            .frame(width: 44)
                    }
                }
                .padding(.vertical, 12).contentShape(Rectangle())
            }
            .accessibilityLabel(chat.name).accessibilityValue(description)
            if let friend, friend.canSend {
                Button { session.capture(for: .direct(friend.id)) } label: {
                    Image(systemName: "camera")
                        .font(.title3)
                        .foregroundStyle(Color.muted)
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.055), in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel("Send photo to \(friend.name)")
            }
        }
        .buttonStyle(.plain)
    }

    private func relativeTime(_ date: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1_440 { return "\(minutes / 60)h" }
        return "\(minutes / 1_440)d"
    }
}

struct Initials: View {
    let name: String
    var highlighted = false

    private var letters: String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let first = parts.first?.prefix(1) ?? ""
        let last = parts.dropFirst().last?.prefix(1) ?? ""
        return (String(first) + last).uppercased()
    }

    private var tint: Color {
        // Keep the same local name's tint across relaunches and row reordering.
        let hue = 244 + name.utf8.reduce(0) { (101 * $0 + Int($1)) % 49 }
        return Color(hue: Double(hue) / 360, saturation: 0.64, brightness: 0.96)
    }

    var body: some View {
        Text(letters)
            .font(.system(.headline, design: .rounded, weight: .bold))
            .lineLimit(1).minimumScaleFactor(0.5).padding(4)
            .frame(width: 46, height: 46)
            .foregroundStyle(tint.mix(with: .white, by: 0.55))
            .background(
                LinearGradient(colors: [tint.opacity(0.5), tint.opacity(0.14)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: Circle())
            .padding(4)
            .overlay { if highlighted { Circle().strokeBorder(Color.glow, lineWidth: 2) } }
            .accessibilityHidden(true)
    }
}
