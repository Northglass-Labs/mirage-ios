import PhotosUI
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
    var recipients = false
    var deletion: UUID?
    struct Menu {
        let id: UUID
        let support: ReactionSupport
    }
    var menu: Menu?
    /// At the end of the list, so new messages scroll into view.
    @ObservationIgnored private var nearBottom = true
    @ObservationIgnored private var missed = false
    /// The item to choose any emoji for.
    var picking: UUID?
    /// The item whose reactions are listed.
    var reactors: UUID?
    /// Your own item whose receipts are listed.
    var details: UUID?
    /// The original of a quote, to scroll to.
    var jump: UUID?
    var highlighted: UUID?
    /// The message field has the keyboard, or should get it.
    var typing = false
    var covered: Bool {
        recipients || deletion != nil || menu != nil || picking != nil || reactors != nil || details != nil
    }

    /// Only the user's own scrolling changes whether to follow.
    func scrolled(moving: Bool, distance: CGFloat) {
        if moving { nearBottom = false }
        // The end moved away under an open menu, not the user.
        else if !missed { nearBottom = distance < 60 }
    }

    /// The end of the list moved. Scrolling under an open menu could make the lazy list drop its row.
    func follow() -> Bool {
        guard nearBottom else { return false }
        if menu != nil { missed = true }
        return menu == nil
    }

    /// The menu closed.
    func catchUp() -> Bool {
        defer { missed = false }
        return missed && nearBottom
    }
}

struct ConversationView: View {
    @Environment(Session.self) private var session
    let thread: ConversationID
    @State private var chosen: [PhotosPickerItem] = []

    var body: some View {
        @Bindable var library = session.library
        // Attached here because the thread itself goes away while its access is renewed, which must not close the
        // picker.
        page.photosPicker(isPresented: $library.picking, selection: $chosen,
                          maxSelectionCount: max(1, LibraryTray.limit - library.items.count),
                          selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current)
            .onChange(of: chosen) {
                guard !chosen.isEmpty else { return }
                session.addLibrary(chosen, to: thread)
                chosen = []
            }
    }

    @ViewBuilder private var page: some View {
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
                            session.path.append(.profile(id))
                        }
                        .frame(minHeight: 44)
                        Text("Nothing is sent or shown here for now. Tap above to see why.")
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

/// A title that is shortened to its room in the bar. The bar gives a long one only the room that is left there, which
/// depends on the iPhone, on iOS and on where Back is. SwiftUI draws all of it anyway, under Back and past the edge.
/// So the whole title is there unseen, for the bar to make room for, and the one that shows is as wide as that room.
private struct BarTitle<Title: View>: View {
    @ViewBuilder let title: (_ room: CGFloat?) -> Title
    @State private var room: CGFloat?
    @State private var place = CGRect.zero

    var body: some View {
        ZStack {
            title(nil).hidden()
                .background(BarRoom(place: place, room: $room))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { place = $0 }
            title(room)
        }
    }
}

/// Finds the narrowest view that the bar has put around a title that doesn't fit.
private struct BarRoom: UIViewRepresentable {
    /// Where the bar has the title. It looks again when that changes.
    let place: CGRect
    @Binding var room: CGFloat?

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        // The title over it takes the touches.
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.found = { if room != $0 { room = $0 } }
        view.look()
    }

    final class Probe: UIView {
        var found: ((CGFloat?) -> Void)?

        /// The room can have changed while another page was over the chat.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            look()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            look()
        }

        func look() {
            DispatchQueue.main.async { [weak self] in // Once it is in the bar.
                guard let self, window != nil else { return }
                let around = sequence(first: self as UIView, next: \.superview).prefix { !($0 is UINavigationBar) }
                let narrowest = around.map(\.bounds.width).min() ?? .infinity
                // A view without a width hasn't been laid out. No title would be left in it.
                guard narrowest > 0 else { return }
                // One that fits is left alone. A room rounded to pixels could cut its last letter.
                found?(narrowest < bounds.width - 1 ? narrowest : nil)
            }
        }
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

    var body: some View {
        @Bindable var controls = controls
        let items = session.thread(for: target.id)
        let policy = session.policy(for: target.id)
        let loading = session.isLoading(target.id)
        VStack(spacing: 0) {
            if session.offline {
                Label("Sync interrupted. Retrying automatically.", systemImage: "arrow.clockwise")
                    .font(.footnote).foregroundStyle(Color.muted)
                    .padding(.horizontal)
            }
            if case .group(let summary, _) = target {
                groupStatus(summary)
            }
            if items.isEmpty, !loading, case .friend(let friend) = target {
                ContentUnavailableView("Start a Conversation", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Send a message or take a photo for \(friend.name)."))
                    .onTapGesture { controls.typing = false }
            } else {
                history(items, loading: loading)
            }
            Composer(thread: target.id, policy: policy)
        }
        .accessibilityHidden(controls.menu != nil)
        .modifier(ItemMenuHost(controls: controls) { menu, frame in
            if let item = items.first(where: { $0.id == menu.id }) {
                itemMenu(item, support: menu.support, frame: frame)
            }
        })
        .animation(.easeOut(duration: 0.15), value: controls.menu?.id)
        .sensoryFeedback(.impact, trigger: controls.menu?.id) { $1 != nil }
        .onChange(of: items.map(\.id)) { _, ids in
            // It can expire or be removed while its menu is open.
            if let id = controls.menu?.id, !ids.contains(id) { controls.menu = nil }
            if let id = controls.picking, !ids.contains(id) { controls.picking = nil }
            if let id = controls.reactors, !ids.contains(id) { controls.reactors = nil }
            if let id = controls.deletion, !ids.contains(id) { controls.deletion = nil }
            if let id = controls.details, !ids.contains(id) { controls.details = nil }
        }
        .environment(controls)
        .toolbar {
            ToolbarItem(placement: .principal) {
                BarTitle { room in title(within: room) }
            }
        }
        .sheet(isPresented: Binding(get: { controls.picking != nil }, set: { if !$0 { controls.picking = nil } })) {
            EmojiPanel(current: items.first { $0.id == controls.picking }?.reaction(of: session.inbox.card?.id)) { emoji in
                if let item = items.first(where: { $0.id == controls.picking }) {
                    react(item.reaction(of: session.inbox.card?.id) == emoji ? nil : emoji, to: item)
                }
                controls.picking = nil
            }
        }
        .sheet(isPresented: Binding(get: { controls.reactors != nil }, set: { if !$0 { controls.reactors = nil } })) {
            if let item = items.first(where: { $0.id == controls.reactors }) { ReactorList(item: item) }
        }
        .sheet(isPresented: Binding(get: { controls.details != nil }, set: { if !$0 { controls.details = nil } })) {
            if let item = items.first(where: { $0.id == controls.details }) { MessageDetails(item: item) }
        }
        .onChange(of: controls.covered || session.viewer.isOpening || session.viewer.isPresenting) {
            controls.typing = false
        }
        #if DEBUG
        .task {
            guard let screen = SyntheticScenario.opened else { return }
            try? await Task.sleep(for: .seconds(1))
            switch screen {
            case "grouprecipients": controls.recipients = true
            case "receipt": controls.details = items.last { $0.hasDetails }?.id
            case "menu": controls.menu = items.last { $0.canDelete }.map { .init(id: $0.id, support: .ready) }
            default: break
            }
        }
        #endif
    }

    private var destination: GroupDestination? {
        guard case .group(let summary, _) = target else { return nil }
        return session.destination(for: summary.id)
    }

    private func react(_ emoji: String?, to item: ChatItem) {
        Task { await session.react(emoji, to: item.id) }
    }

    private func itemMenu(_ item: ChatItem, support: ReactionSupport, frame: CGRect) -> some View {
        let mine = item.reaction(of: session.inbox.card?.id)
        let audience = if case .friend(let friend) = target { friend.name } else { "the group" }
        return ItemMenu(frame: frame, trailing: item.outgoing, support: support, mine: mine, audience: audience) { emoji in
            controls.menu = nil
            react(emoji, to: item)
        } more: {
            controls.menu = nil
            controls.picking = item.id
        } close: {
            controls.menu = nil
        } actions: {
            if let note = session.openNote(for: item) { MenuNote(text: note, icon: "checkmark.circle.fill") }
            // The bar can't show a choice that came from the full panel.
            if support == .ready, let mine, !Emoji.defaults.contains(mine) {
                MenuAction(title: "Remove Reaction", icon: "minus.circle") {
                    controls.menu = nil
                    react(nil, to: item)
                }
            }
            if item.savedKind != nil {
                MenuAction(title: "Save to Camera Roll", icon: "square.and.arrow.down") {
                    controls.menu = nil
                    Task { await session.saveItem(item.id) }
                }
            }
            if item.canDelete {
                MenuAction(title: "Delete", icon: "trash", destructive: true) {
                    controls.menu = nil
                    controls.deletion = item.id
                }
            }
        }
    }

    @ViewBuilder private func title(within room: CGFloat?) -> some View {
        switch target {
        case .friend(let friend):
            Button {
                session.path.append(.profile(friend.id))
            } label: {
                HStack(spacing: 5) {
                    Text(friend.name).font(.headline).foregroundStyle(Color.primary).lineLimit(1)
                    Image(systemName: friend.verified ? "checkmark.seal.fill" : "info.circle")
                        .font(.subheadline)
                }.frame(maxWidth: room, minHeight: 44)
            }
            .accessibilityLabel(friend.name)
            .accessibilityValue(friend.verified ? "Verified" : "")
            .accessibilityHint("Show details")
        case .group(let summary, _):
            Button {
                session.path.append(.groupDetails(summary.id))
            } label: {
                HStack(spacing: 6) {
                    if let emoji = summary.emoji { Text(verbatim: emoji).font(.headline) }
                    else { Image(systemName: "person.2.fill").font(.subheadline) }
                    Text(summary.title).font(.headline).foregroundStyle(Color.primary).lineLimit(1)
                    Image(systemName: "chevron.right").font(.footnote.bold())
                }.frame(maxWidth: room, minHeight: 44)
            }
            .accessibilityLabel(summary.title)
            .accessibilityValue(summary.memberCount == 1 ? "1 member" : "\(summary.memberCount) members")
            .accessibilityHint("Show group details")
        }
    }

    @ViewBuilder private func groupStatus(_ summary: GroupSummary) -> some View {
        if !summary.active {
            Label("Archived Group", systemImage: "archivebox").foregroundStyle(Color.muted)
        } else if let pending = summary.pending {
            Label(pending.label, systemImage: "clock").foregroundStyle(Color.muted)
        } else if summary.memberCount == 1 {
            Text("You’re the only member.").font(.footnote).foregroundStyle(Color.muted)
        } else if let problem = summary.keyProblem {
            Button(problem == .different ? "A member has a different key" : "A safety number changed",
                   systemImage: "exclamationmark.shield") {
                session.path.append(.groupDetails(summary.id))
            }
            .foregroundStyle(Color.caution).frame(minHeight: 44)
        }
        lostTimer(summary)
    }

    /// Nothing can be sent while a group's last timer couldn't be verified, and nothing else in the chat says why.
    @ViewBuilder private func lostTimer(_ summary: GroupSummary) -> some View {
        if let destination, destination.roster.unavailablePolicy != nil, !destination.changingTimer {
            if destination.timerAudience != nil {
                Button(destination.timerLabel, systemImage: "timer") { session.path.append(.groupDetails(summary.id)) }
                    .foregroundStyle(Color.caution).frame(minHeight: 44)
            } else if summary.pending == nil, summary.keyProblem == nil, summary.connecting.isEmpty {
                // Whoever set it is still in the group. The others can set a new one.
                Label(destination.timerLabel, systemImage: "timer").foregroundStyle(Color.muted)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Chat timer").accessibilityValue(destination.timerLabel)
            }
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

    private func history(_ items: [ChatItem], loading: Bool) -> some View {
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
                    if loading { ProgressView().accessibilityLabel("Loading") }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Color.clear.frame(height: 1).id("latest")
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .onScrollPhaseChange { _, phase, context in
                let moving = phase == .interacting || phase == .decelerating
                guard moving || phase == .idle else { return }
                let geometry = context.geometry
                controls.scrolled(moving: moving, distance: geometry.contentSize.height - geometry.visibleRect.maxY)
            }
            // LazyVStack revises its height estimates while scrolling. Feeding those
            // changes back into scrollTo can trap iOS 18 in a layout loop.
            .onChange(of: items.last?.id) {
                if controls.follow() { proxy.scrollTo("latest", anchor: .bottom) }
            }
            // Counts make a row taller. Someone at the end stays there, and nobody else moves.
            .onChange(of: items.count(where: \.hasReactions)) {
                if controls.follow() { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .onChange(of: loading) {
                if controls.follow() { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, _ in
                if controls.follow() { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .task(id: controls.jump) {
                guard let id = controls.jump else { return }
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
                controls.highlighted = id
                try? await Task.sleep(for: .seconds(1.1))
                guard !Task.isCancelled else { return }
                controls.highlighted = nil
                controls.jump = nil
            }
            .onChange(of: controls.menu == nil) { _, closed in
                if closed, controls.catchUp() { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .solidUnderBar()
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded { controls.typing = false })
        }
    }
}

struct ChatTimer: View {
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
            List {
                Section {
                    ForEach(ChatDuration.allCases, id: \.self) { duration in
                        let selected = session.timer(of: thread) == duration
                        Button {
                            if selected { dismiss() }
                            else { choose(duration) }
                        } label: {
                            HStack {
                                Text(duration.label)
                                Spacer()
                                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.glow) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(duration.label)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                } header: {
                    if group?.roster.unavailablePolicy != nil {
                        Text("The previous timer couldn’t be verified. Choose a new timer to continue.")
                            .foregroundStyle(Color.caution).textCase(nil)
                    }
                } footer: {
                    Text("Applies to new messages. \(group == nil ? "Either of you" : "Anyone in the group") can change it.")
                        .foregroundStyle(Color.muted)
                }
            }
            .listPage()
            .navigationTitle("Chat Timer").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .tint(.glow)
            .alert("Couldn’t change the timer", isPresented: $failed) {
                Button("OK") {}
            } message: { Text("Check your connection and storage, then try again.") }
            .systemButtons()
            .disabled(saving)
        }
        .interactiveDismissDisabled(saving)
        .onAppear { reviewed = group }
    }

    private func choose(_ duration: ChatDuration) {
        guard !saving else { return }
        guard session.showsTimer(of: thread) else { dismiss(); return }
        saving = true
        Task {
            defer { saving = false }
            do {
                switch thread {
                case .direct(let peer):
                    _ = try await session.exchange.setDuration(duration, for: peer)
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
            Text("Saved on This iPhone").font(.headline)
            VStack {
                ForEach(copies) { copy in
                    HStack {
                        Text(copy.sent, format: .dateTime.year().month().day().hour().minute())
                            .font(.subheadline).foregroundStyle(Color.muted)
                        Spacer()
                        Button("Delete", systemImage: "trash") { deletion = copy.id }
                            .frame(minWidth: 44, minHeight: 44)
                            .confirmDeletion(of: copy.id, $deletion)
                    }
                }
            }
        }
    }
}

private extension View {
    /// Keeps the clock legible above pictures.
    @ViewBuilder func solidUnderBar() -> some View {
        if #available(iOS 26, *) {
            // The system's own edge turns the clock and the name white above a dark picture, also in light. Its
            // hard one doesn't, but keeps the last look when the iPhone turns light or dark.
            scrollEdgeEffectHidden(true, for: .top).safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(maxWidth: .infinity).frame(height: 0).background(Color.ink, ignoresSafeAreaEdges: .top)
            }
        } else { self }
    }
}

extension View {
    /// Attach it to the item itself. iOS 26 points the question at the view that asks it.
    func confirmDeletion(of item: UUID, _ chosen: Binding<UUID?>) -> some View {
        modifier(DeleteCopy(id: Binding(get: { chosen.wrappedValue == item ? item : nil }, set: {
            if $0 == nil, chosen.wrappedValue == item { chosen.wrappedValue = nil }
        })))
    }
}

private struct DeleteCopy: ViewModifier {
    @Environment(Session.self) private var session
    @Binding var id: UUID?

    func body(content: Content) -> some View {
        content.tint(.glow).confirmationDialog("Delete your copy?", isPresented: Binding(
            get: { id != nil }, set: { if !$0 { id = nil } }
        ), titleVisibility: .visible, presenting: id) { item in
            Button("Delete from This iPhone", role: .destructive) {
                Task {
                    do { try await session.deleteItem(item) }
                    catch { session.alert = "Couldn’t delete that copy. Please try again." }
                }
            }
        } message: { _ in Text("This won’t cancel delivery or remove anyone else’s copy.") }
        .systemButtons()
    }
}
