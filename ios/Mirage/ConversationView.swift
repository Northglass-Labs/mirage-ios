import SwiftUI

extension ChatDuration {
    var label: String {
        switch self {
        case .fiveMinutes: "5 minutes"
        case .oneHour: "1 hour"
        case .oneDay: "24 hours"
        case .sevenDays: "7 days"
        case .fourteenDays: "14 days"
        case .thirtyDays: "30 days"
        case .never: "No deletion"
        }
    }
}

// Keep only presentation state here. Session owns the verified thread.
@MainActor @Observable
final class ThreadControls {
    var timer = false
    var recipients = false
    var deletion: UUID?
    var replacement: (asset: UUID, replay: UUID)?
    var covered: Bool { timer || recipients || deletion != nil || replacement != nil }
}

struct ConversationView: View {
    @Environment(Session.self) private var session
    let thread: ConversationID

    var body: some View {
        switch thread {
        case .direct(let id): direct(id)
        case .group(let id):
            Group {
                if let summary = session.inbox.groups.first(where: { $0.id == id }),
                   let details = session.details(for: id), session.isViewing(thread) {
                    ThreadView(target: .group(summary, details))
                } else {
                    ProgressView()
                }
            }
            .background(Color.ink.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func direct(_ id: UUID) -> some View {
        Group {
            if let friend = session.friend(id), !friend.canSend {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Button(friend.state, systemImage: "exclamationmark.shield") {
                            session.path.append(.verify(id))
                        }
                        .frame(minHeight: 44)
                        Text("Sending and viewing are blocked. Verify this friend again to continue.")
                        BlockedCopies(peer: id)
                    }.padding(22)
                }
            } else if let friend = session.friend(id), session.isViewing(id) {
                ThreadView(target: .friend(friend)).id(friend.card.identityKey)
            } else {
                ProgressView()
            }
        }
        .background(Color.ink.ignoresSafeArea())
        .navigationTitle(session.friend(id)?.name ?? "Conversation")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ThreadView: View {
    enum Target {
        case friend(Friend)
        case group(GroupSummary, GroupDetails)

        var id: ConversationID {
            switch self {
            case .friend(let friend): .direct(friend.id)
            case .group(let group, _): .group(group.id)
            }
        }
    }

    @Environment(Session.self) private var session
    let target: Target
    @State private var controls = ThreadControls()
    @State private var nearBottom = true
    @State private var titleWidth: CGFloat = 168
    @FocusState private var typing: Bool

    var body: some View {
        @Bindable var controls = controls
        let items = session.thread(for: target.id)
        let policy = session.policy(for: target.id)
        VStack(spacing: 0) {
            if session.offline {
                Label("Sync interrupted. Retrying automatically.", systemImage: "arrow.clockwise")
                    .font(.footnote).foregroundStyle(Color.muted)
                    .padding(.horizontal)
            }
            if case .group(let summary, _) = target {
                groupStatus(summary)
            }
            if items.isEmpty, case .friend(let friend) = target {
                ContentUnavailableView("Start a conversation", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Send a message or take a photo for \(friend.name)."))
                    .onTapGesture { typing = false }
            } else {
                history(items)
            }
            Composer(thread: target.id, policy: policy).focused($typing)
        }
        .environment(controls)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            // Leave space for the back control on either side of a centered title.
            titleWidth = max(100, width - 148)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                switch target {
                case .friend(let friend):
                    Button {
                        session.path.append(.verify(friend.id))
                    } label: {
                        HStack(spacing: 5) {
                            Text(friend.name).font(.headline).foregroundStyle(.white).lineLimit(1)
                            Image(systemName: friend.verified ? "checkmark.seal.fill" : "info.circle")
                                .font(.subheadline)
                        }.frame(minHeight: 44)
                    }
                    .accessibilityLabel(friend.state)
                    .accessibilityValue(friend.name)
                    .accessibilityHint("Show details and review safety number")
                case .group(let summary, _):
                    Button {
                        session.path.append(.groupDetails(summary.id))
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "person.2.fill").font(.subheadline)
                            Text(summary.title).font(.headline).foregroundStyle(.white).lineLimit(1)
                            Image(systemName: "chevron.right").font(.footnote.bold())
                        }.frame(maxWidth: titleWidth, minHeight: 44)
                    }
                    .accessibilityLabel(summary.title)
                    .accessibilityValue(summary.memberCount == 1 ? "1 member" : "\(summary.memberCount) members")
                    .accessibilityHint("Show group details")
                }
            }
            if case .friend = target {
                ToolbarItem(placement: .topBarTrailing) {
                    let duration = policy.duration
                    Button {
                        typing = false
                        controls.timer = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "timer")
                            Text(duration.label).lineLimit(1).minimumScaleFactor(0.7)
                        }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                    }
                    .accessibilityLabel("Chat timer").accessibilityValue(duration.label)
                }
            }
        }
        .sheet(isPresented: $controls.timer) {
            ChatTimer(thread: target.id)
        }
        .confirmDeletion($controls.deletion)
        .alert("Give up your current replay?", isPresented: Binding(
            get: { controls.replacement != nil }, set: { if !$0 { controls.replacement = nil } }
        ), presenting: controls.replacement) { choice in
            Button("Give up replay and open", role: .destructive) {
                session.openSnap(choice.asset, in: target.id, replacing: choice.replay)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Opening this snap replaces your unused replay. You can replay the earlier snap first.")
        }
        .onChange(of: controls.covered || session.viewer.isOpening || session.viewer.isPresenting) {
            typing = false
        }
    }

    @ViewBuilder private func groupStatus(_ summary: GroupSummary) -> some View {
        if !summary.active {
            Label("Archived group", systemImage: "archivebox").foregroundStyle(Color.muted)
        } else if let pending = summary.pending {
            Label(pending.label, systemImage: "clock").foregroundStyle(Color.muted)
        } else if summary.memberCount == 1 {
            Text("You’re the only member.").font(.footnote).foregroundStyle(Color.muted)
        } else if !summary.missingChecks.isEmpty {
            Button("Review verification", systemImage: "checkmark.shield") {
                session.path.append(.groupDetails(summary.id))
            }
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder private var membership: some View {
        if case .group(let summary, let details) = target {
            if let notice = details.notice {
                Text(notice).font(.footnote.weight(.medium)).foregroundStyle(Color.muted)
            } else if summary.active, let creator = details.creator {
                Text(creator.isMe ? "You created this group." : "\(creator.name) added you to this group.")
                    .font(.footnote.weight(.medium)).foregroundStyle(Color.muted)
            }
        }
    }

    private func history(_ items: [ChatItem]) -> some View {
        // A change belongs after earlier deliveries, before the first message
        // for the current membership. Refreshing never appends another copy.
        let transition: Int? = {
            guard case .group(_, let details) = target else { return nil }
            guard details.notice != nil else { return 0 }
            return items.firstIndex { $0.group?.revision == details.roster.revision } ?? items.count
        }()
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if case .group = target { BlockedCopies(thread: target.id) }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if transition == index { membership }
                        if index == 0 || !Calendar.current.isDate(items[index - 1].sent, inSameDayAs: item.sent) {
                            Text(item.sent.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption.weight(.semibold)).foregroundStyle(Color.muted)
                                .padding(.vertical, 6).accessibilityAddTraits(.isHeader)
                        }
                        MessageRow(item: item)
                    }
                    if transition == items.count { membership }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Color.clear.frame(height: 1).id("latest")
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            // Only user scrolling changes whether to follow.
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting || phase == .decelerating {
                    nearBottom = false
                } else if phase == .idle {
                    let geometry = context.geometry
                    nearBottom = geometry.contentSize.height - geometry.visibleRect.maxY < 60
                }
            }
            // LazyVStack revises its height estimates while scrolling. Feeding those
            // changes back into scrollTo can trap iOS 18 in a layout loop.
            .onChange(of: items.last?.id) {
                if nearBottom { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, _ in
                if nearBottom { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded { typing = false })
        }
    }
}

private struct ChatTimer: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let thread: ConversationID
    @State private var reviewed: GroupDestination?
    @State private var saving = false
    @State private var failed = false

    private var group: GroupDestination? {
        guard case .group(let id) = thread else { return nil }
        return session.destination(for: id)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if case .group = thread {
                        if group?.roster.unavailablePolicy != nil {
                            Text("The previous timer couldn’t be verified. Choose a new timer to continue.")
                                .foregroundStyle(.orange)
                        }
                        Text("Anyone who can message every member can choose when new messages, saved photos and saved videos disappear. Earlier messages keep their timers.")
                    } else {
                        Text("Either of you can choose when new messages, saved photos and saved videos disappear. Earlier messages keep their timers.")
                    }
                    VStack(spacing: 0) {
                        ForEach(ChatDuration.allCases, id: \.self) { duration in
                            let selected = group?.roster.unavailablePolicy == nil && session.policy(for: thread).duration == duration
                            Button {
                                if selected { dismiss() }
                                else { choose(duration) }
                            } label: {
                                HStack {
                                    Text(duration.label)
                                    Spacer()
                                    if selected { Image(systemName: "checkmark.circle.fill").font(.title3) }
                                }
                                .fontWeight(selected ? .semibold : .regular)
                                .foregroundStyle(selected ? Color.glow : .white)
                                .padding(.horizontal, 18).frame(minHeight: 52)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel(duration.label)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            if duration != .never { Divider().padding(.leading, 18) }
                        }
                    }
                    .background(Color.lagoon.opacity(0.64), in: RoundedRectangle(cornerRadius: 22))
                    VStack(alignment: .leading, spacing: 10) {
                        Label("When the timer starts", systemImage: "timer")
                            .font(.headline).foregroundStyle(.white)
                        Text("On your phone, the countdown starts when you send. For each recipient, it starts when they first see the message or photo, or open a timed photo or video.")
                        Text("No deletion keeps each copy until it’s removed on that phone. View-once and replay snaps keep their own rules.")
                        Label("Open receipts", systemImage: "eye")
                            .font(.headline).foregroundStyle(.white)
                        Text("When a photo or video appears, Mirage sends an encrypted receipt to its sender. This includes photos shown in chat. Text messages don’t send receipts.")
                    }
                    .font(.subheadline).foregroundStyle(Color.muted).lineSpacing(2)
                }
                .padding(22)
            }
            .background(Color.ink.ignoresSafeArea())
            .navigationTitle("Chat timer").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("Couldn’t change the timer", isPresented: $failed) {
                Button("OK") {}
            } message: { Text("Check verification and storage, then try again.") }
            .disabled(saving)
        }
        .interactiveDismissDisabled(saving)
        .onAppear { reviewed = group }
    }

    private func choose(_ duration: ChatDuration) {
        guard !saving, session.isViewing(thread) else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                switch thread {
                case .direct(let peer):
                    _ = try await session.exchange.setDuration(duration, for: peer)
                    await session.refresh()
                    session.sync()
                case .group:
                    guard let reviewed, let target = group, target.change(since: reviewed) == nil,
                          let expected = reviewed.timerAudience,
                          await session.sendGroup(.timer(duration), expected: expected) else {
                        failed = true
                        return
                    }
                }
                dismiss()
            } catch {
                await session.refresh()
                failed = true
            }
        }
    }
}

struct BlockedCopies: View {
    @Environment(Session.self) private var session
    let thread: ConversationID

    init(peer: UUID) { thread = .direct(peer) }
    init(thread: ConversationID) { self.thread = thread }

    @State private var deletion: UUID?

    var body: some View {
        let copies = session.inbox.blockedCopies(for: thread)
        if !copies.isEmpty {
            Divider()
            Text("Saved on this iPhone").font(.headline)
            VStack {
                ForEach(copies) { copy in
                    HStack {
                        Text(copy.sent, format: .dateTime.year().month().day().hour().minute())
                            .font(.subheadline).foregroundStyle(Color.muted)
                        Spacer()
                        Button("Delete", systemImage: "trash") { deletion = copy.id }
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
            .confirmDeletion($deletion)
        }
    }
}

private extension View {
    func confirmDeletion(_ id: Binding<UUID?>) -> some View {
        modifier(DeleteCopy(id: id))
    }
}

private struct DeleteCopy: ViewModifier {
    @Environment(Session.self) private var session
    @Binding var id: UUID?

    func body(content: Content) -> some View {
        content.confirmationDialog("Delete your copy?", isPresented: Binding(
            get: { id != nil }, set: { if !$0 { id = nil } }
        ), titleVisibility: .visible, presenting: id) { item in
            Button("Delete from this iPhone", role: .destructive) {
                Task {
                    do { try await session.deleteItem(item) }
                    catch { session.alert = "Couldn’t delete that copy. Please try again." }
                }
            }
        } message: { _ in Text("This won’t cancel delivery or remove anyone else’s copy.") }
    }
}
