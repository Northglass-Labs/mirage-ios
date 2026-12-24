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
                        }
                    }
                    .padding(.horizontal, 16)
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
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var iconSize = 15.0
    let chat: Chat
    let now: Date

    private var friend: Friend? {
        if case .friend(let friend, _) = chat { return friend }
        return nil
    }
    private var activity: ChatActivity? { chat.activity }
    private var unread: Int { activity?.unread ?? 0 }

    private var opensSnaps: Bool { friend?.canSend != false && (activity?.snaps ?? 0) > 0 }

    private func enter() {
        if let friend, !friend.canSend { session.path.append(.verify(friend.id)) }
        else { session.path.append(.conversation(chat.id)) }
    }

    private var state: (label: String, icon: String) {
        switch chat {
        case .friend(let friend, _):
            if friend.changed { return (friend.state, "exclamationmark.shield") }
            guard friend.canSend else { return (friend.state, friend.waiting ? "clock" : "shield") }
            return (friend.state, friend.verified ? "checkmark.shield" : "person.2")
        case .group(let group):
            guard group.active else { return ("Archived group", "archivebox") }
            if let pending = group.pending { return (pending.label, "clock") }
            if !group.missingChecks.isEmpty { return ("Verification needed", "exclamationmark.shield") }
            return ("\(group.memberCount) members", "person.2")
        }
    }

    private var subtitle: String {
        guard let activity else { return state.label }
        return "\(activity.compactLabel) ·\u{00a0}\(activity.age(at: now))"
    }

    @ViewBuilder private var icon: some View {
        let blue = Color(red: 0.33, green: 0.70, blue: 1)
        let kind = activity?.kind
        switch kind {
        case .newMessage, .messageReceived:
            Image(systemName: kind == .newMessage ? "bubble.left.fill" : "bubble.left")
                .foregroundStyle(blue)
        case .photoSent, .videoSent, .messageSent:
            let accent = kind == .videoSent ? Color.glow : MediaGlyph.photoColor
            MediaGlyph(outgoing: true, filled: activity?.opened == nil && (kind != .messageSent || activity?.stage != .read),
                       video: kind == .videoSent, size: iconSize)
                .foregroundStyle(kind == .messageSent ? blue : accent)
        case .newSnap, .newVideo, .photoReceived, .videoReceived:
            let video = kind == .newVideo || kind == .videoReceived
            MediaGlyph(outgoing: false, filled: kind == .newSnap || kind == .newVideo, video: video, size: iconSize)
                .foregroundStyle(video ? Color.glow : MediaGlyph.photoColor)
        case .timer: Image(systemName: "timer")
        case .photoSaved, .videoSaved: Image(systemName: "square.and.arrow.down")
        case .failed: Image(systemName: "exclamationmark.circle")
        case .queued, .partial: Image(systemName: "clock")
        case nil: Image(systemName: state.icon)
        }
    }

    private var emoji: String? {
        guard case .group(let group) = chat else { return nil }
        return group.emoji
    }

    private var description: String {
        var parts = [activity?.label ?? state.label]
        if unread > 0 { parts.append("\(unread) unread") }
        if let activity {
            if activity.kind == .newSnap { parts.append("Photo") }
            parts.append(activity.sent.formatted(.relative(presentation: .named)))
            parts.append(state.label)
        }
        if friend == nil { parts.append("Group chat") }
        return parts.joined(separator: ", ")
    }

    private var name: some View {
        HStack(spacing: 8) {
            Text(chat.name)
                .font(.title3.weight(unread > 0 ? .semibold : .medium))
                .foregroundStyle(.white)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            if case .group(let group) = chat, activity != nil,
               !group.active || group.pending != nil || !group.missingChecks.isEmpty {
                Image(systemName: state.icon).font(.footnote).foregroundStyle(Color.muted)
            }
            if unread > 0 {
                Text("\(unread)").font(.caption.bold()).monospacedDigit()
                    .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 20).fixedSize()
                    .background(Color.glow, in: Capsule()).foregroundStyle(Color.ink)
            }
        }
    }

    private var details: some View {
        let baseline = iconSize * 0.36
        return VStack(alignment: .leading, spacing: 4) {
            name
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                icon.fontWeight(.semibold)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + baseline }
                Text(subtitle).fontWeight(unread > 0 ? .semibold : .medium)
            }
            .font(.subheadline)
            .foregroundStyle(friend?.changed == true || activity?.kind == .failed ? Color.orange : .muted)
        }
        .multilineTextAlignment(.leading)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: enter) {
                Group {
                    if let friend {
                        Initials(name: friend.name, highlighted: unread > 0, diameter: 56)
                    } else {
                        GroupIcon(emoji: emoji, highlighted: unread > 0, diameter: 56)
                    }
                }
                .padding(.vertical, 9).contentShape(Rectangle())
            }
            .accessibilityLabel("Open chat with \(chat.name)")
            // Without verification both controls do the same.
            .accessibilityHidden(friend?.canSend == false)
            Button {
                if opensSnaps { session.openSnaps(in: chat.id) } else { enter() }
            } label: {
                HStack(spacing: 12) {
                    details
                    Spacer(minLength: 0)
                    if friend?.canSend == false {
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(Color.muted)
                            .frame(width: 44)
                    }
                }
                .padding(.vertical, 9).padding(.leading, 4)
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .accessibilityLabel(chat.name).accessibilityValue(description)
            .accessibilityHint(opensSnaps ? "Opens the new snaps" : "")
            if let friend, friend.canSend {
                Button { session.capture(for: .direct(friend.id)) } label: {
                    Image(systemName: "camera")
                        .font(.title3)
                        .foregroundStyle(Color.muted.opacity(0.75))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Send photo to \(friend.name)")
            }
        }
        .buttonStyle(.plain)
    }
}

struct Initials: View {
    let name: String
    var highlighted = false
    var diameter: CGFloat = 46

    private var letters: String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let first = parts.first?.prefix(1) ?? ""
        let last = parts.dropFirst().last?.prefix(1) ?? ""
        return (String(first) + last).uppercased()
    }

    private var tint: Color {
        // Keep the same local name's tint across relaunches and row reordering.
        let hue = 206 + name.utf8.reduce(0) { (101 * $0 + Int($1)) % 131 }
        return Color(hue: Double(hue) / 360, saturation: 0.58, brightness: 0.96)
    }

    var body: some View {
        Text(letters)
            .font(.system(.title3, design: .rounded, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.5).padding(4)
            .frame(width: diameter, height: diameter)
            .foregroundStyle(tint.mix(with: .white, by: 0.78))
            .background(
                LinearGradient(colors: [tint.opacity(0.68), tint.opacity(0.22)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: Circle())
            .padding(4)
            .overlay { if highlighted { Circle().strokeBorder(Color.glow, lineWidth: 2) } }
            .accessibilityHidden(true)
    }
}
