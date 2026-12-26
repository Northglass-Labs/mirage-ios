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
    @Namespace private var space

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
        let rows = chats, requests = session.inbox.requests
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            List {
                if session.offline {
                    Label("Sync interrupted. Retrying automatically.", systemImage: "arrow.clockwise")
                        .font(.footnote).foregroundStyle(Color.muted)
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
                if !requests.isEmpty { FriendRequestsView(requests: requests) }
                Section {
                    ForEach(session.inbox.creatingGroups, id: \.self) { title in
                        Label("Creating \(title)…", systemImage: "clock")
                    }
                    ForEach(rows) { chat in
                        ChatRow(chat: chat, now: clock.date, space: space)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
                    }
                }
                .listRowBackground(Color.clear)
                .listSectionSeparator(.hidden)
            }
            .listStyle(.plain)
        }
        .scrollContentBackground(.hidden)
        .background(Color.ink.ignoresSafeArea())
        .refreshable { session.sync() }
        .playsStories(from: .chats, in: space)
        .overlay {
            if rows.isEmpty && session.inbox.creatingGroups.isEmpty && requests.isEmpty {
                ContentUnavailableView("No Chats Yet", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Add a friend to start sharing messages and photos."))
            }
        }
    }
}

private struct ChatRow: View {
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var iconSize = 15.0
    let chat: Chat
    let now: Date
    let space: Namespace.ID

    private var friend: Friend? {
        if case .friend(let friend, _) = chat { return friend }
        return nil
    }
    private var activity: ChatActivity? { chat.activity }
    private var unread: Int { activity?.unread ?? 0 }
    private var news: StoryShelf.Reel? { friend.flatMap { session.shelf.news(from: $0.id) } }

    private var canSend: Bool {
        switch chat {
        case .friend(let friend, _): friend.canSend
        case .group(let group): group.canSend
        }
    }

    private var opensSnaps: Bool { friend?.canSend != false && (activity?.snaps ?? 0) > 0 }

    private func enter() {
        if let friend, !friend.canSend { session.path.append(.profile(friend.id)) }
        else { session.path.append(.conversation(chat.id)) }
    }

    private var state: (label: String, icon: String) {
        switch chat {
        case .friend(let friend, _):
            if friend.changed { return (friend.state, "exclamationmark.shield") }
            guard friend.canSend else { return (friend.state, friend.unconfirmed ? "person.crop.circle.badge.questionmark" : "shield") }
            return (friend.state, "person.2")
        case .group(let group):
            guard group.active else { return ("Archived group", "archivebox") }
            if let pending = group.pending { return (pending.label, "clock") }
            if let problem = group.keyProblem {
                return (problem == .different ? "Different key for a member" : "Safety number changed", "exclamationmark.shield")
            }
            return ("\(group.memberCount) members", "person.2")
        }
    }

    private var subtitle: String {
        guard let activity else { return state.label }
        return "\(activity.compactLabel) ·\u{00a0}\(activity.age(at: now))"
    }

    @ViewBuilder private var icon: some View {
        let kind = activity?.kind
        switch kind {
        case .newMessage, .messageReceived:
            Image(systemName: kind == .newMessage ? "bubble.left.fill" : "bubble.left")
                .foregroundStyle(Color.message)
        case .photoSent, .videoSent, .messageSent:
            let accent = kind == .videoSent ? Color.glow : .photo
            MediaGlyph(outgoing: true, filled: activity?.opened == nil && (kind != .messageSent || activity?.stage != .read),
                       video: kind == .videoSent, size: iconSize)
                .foregroundStyle(kind == .messageSent ? Color.message : accent)
        case .newSnap, .newVideo, .photoReceived, .videoReceived:
            let video = kind == .newVideo || kind == .videoReceived
            MediaGlyph(outgoing: false, filled: kind == .newSnap || kind == .newVideo, video: video, size: iconSize)
                .foregroundStyle(video ? Color.glow : .photo)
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
                .foregroundStyle(.primary)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            if case .group(let group) = chat, activity != nil,
               !group.active || group.pending != nil || group.keyProblem != nil {
                Image(systemName: state.icon).font(.footnote).foregroundStyle(Color.muted)
            }
            if unread > 0 {
                Text("\(unread)").font(.caption.bold()).monospacedDigit()
                    .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 20).fixedSize()
                    .background(Color.glow, in: Capsule()).foregroundStyle(Color.onGlow)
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
            .foregroundStyle(friend?.changed == true || activity?.kind == .failed ? Color.caution : .muted)
        }
        .multilineTextAlignment(.leading)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    /// Its picture, as on the Stories page.
    private func story(_ news: StoryShelf.Reel) -> some View {
        StoryPicture(item: news.cover)
            .frame(width: 56, height: 56).clipShape(Circle())
            .matchedTransitionSource(id: news.author, in: space) { $0.clipShape(RoundedRectangle(cornerRadius: 28)) }
            .padding(4)
            .overlay { Circle().strokeBorder(Color.glow, lineWidth: 2.5) }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if let news { session.openStory(of: news.author, from: .chats) } else { enter() }
            } label: {
                Group {
                    if let news { story(news) }
                    else if let friend { Initials(name: friend.name, diameter: 56) }
                    else { GroupIcon(emoji: emoji, diameter: 56) }
                }
                .padding(.vertical, 9).contentShape(Rectangle())
            }
            .accessibilityLabel(news == nil ? "Open chat with \(chat.name)" : "\(chat.name)’s new story")
            // Without verification both controls do the same.
            .accessibilityHidden(friend?.canSend == false)
            Button {
                if opensSnaps { session.openSnaps(in: chat.id) } else { enter() }
            } label: {
                HStack(spacing: 12) {
                    details
                    Spacer(minLength: 0)
                    if friend?.canSend == false {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .frame(width: 44)
                    }
                }
                .padding(.vertical, 9).padding(.leading, 4)
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .accessibilityLabel(chat.name).accessibilityValue(description)
            .accessibilityHint(opensSnaps ? "Opens the new snaps" : "")
            if canSend {
                Button { session.capture(for: chat.id) } label: {
                    Image(systemName: "camera")
                        .font(.title3)
                        .foregroundStyle(Color.muted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Send photo to \(chat.name)")
            }
        }
        .buttonStyle(.plain)
    }
}

struct Initials: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    var diameter: CGFloat = 46

    private var letters: String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let first = parts.first?.prefix(1) ?? ""
        let last = parts.dropFirst().last?.prefix(1) ?? ""
        return (String(first) + last).uppercased()
    }

    private var tint: Color { Self.tint(of: name) }

    static func tint(of name: String) -> Color {
        // Keep the same local name's tint across relaunches and row reordering.
        let hue = 206 + name.utf8.reduce(0) { (101 * $0 + Int($1)) % 131 }
        return Color(hue: Double(hue) / 360, saturation: 0.58, brightness: 0.96)
    }

    static func ink(on tint: Color, in scheme: ColorScheme) -> Color {
        scheme == .dark ? tint.mix(with: .white, by: 0.78) : tint.mix(with: .black, by: 0.62)
    }

    /// Of the tint, from one end of the circle to the other.
    static func strengths(in scheme: ColorScheme) -> [Double] { [scheme == .dark ? 0.58 : 0.4, 0.22] }

    var body: some View {
        Text(letters)
            // The circle doesn't grow with the text size, so neither do the letters in it.
            .font(.system(size: diameter * 0.4, weight: .semibold, design: .rounded))
            .lineLimit(1).minimumScaleFactor(0.5).padding(4)
            .frame(width: diameter, height: diameter)
            .foregroundStyle(Self.ink(on: tint, in: scheme))
            .background(
                LinearGradient(colors: Self.strengths(in: scheme).map { tint.opacity($0) },
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: Circle())
            .padding(4)
            .accessibilityHidden(true)
    }
}
