import SwiftUI

struct ReviewView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let draft: Draft
    let replyTo: ConversationID?
    @State private var policy = Retention.once
    @State private var seconds: Int? = 10
    @State private var selection: ConversationID?
    @State private var inspecting = false
    @State private var sending = false

    private var friends: [Friend] { session.inbox.friends.filter(\.verified) }

    private var groups: [GroupDestination] {
        session.inbox.groups.compactMap { session.destination(for: $0.id) }
            .filter(\.canSend).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    private var thread: ConversationID? { replyTo ?? selection }
    private var friend: Friend? {
        guard case .direct(let id) = thread else { return nil }
        return friends.first { $0.id == id }
    }
    private var group: GroupDestination? {
        guard case .group(let id) = thread else { return nil }
        return session.destination(for: id)
    }
    private var title: String? { group?.title ?? friend?.groupName }
    private var savedTimer: ChatPolicy? {
        guard policy == .saved else { return nil }
        if let group { return group.roster.unavailablePolicy == nil ? group.roster.policy : nil }
        return friend?.policy
    }
    private var change: String? {
        guard let group, let prior = session.photoReview else { return nil }
        return group.change(since: prior)
    }
    private var ready: Bool {
        if let group { return group.canSend && session.photoReview != nil && change == nil }
        return friend != nil
    }
    private var pickerLabel: String { title ?? (groups.isEmpty ? "Choose friend" : "Choose recipient") }
    private var empty: Bool { replyTo == nil && friends.isEmpty && groups.isEmpty }
    private var layout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }
    private var panelHeight: CGFloat {
        if typeSize.isAccessibilitySize { return 500 }
        if empty { return 154 }
        let base: CGFloat = group == nil ? 236 : 294
        return base + (savedTimer == nil ? 0 : 36) + (change == nil ? 0 : 60)
    }

    var body: some View {
        if session.canReviewPhoto {
            review
        } else {
            ContentUnavailableView {
                Label("Photo review paused", systemImage: "lock")
            } description: {
                Text("Mirage needs to check your group before showing this photo.")
            } actions: {
                Button("Try again") { Task { await session.refresh() } }
                Button("Discard photo", role: .destructive) { session.draft = nil }
            }
            .background(Color.ink.ignoresSafeArea())
            .onAppear { inspecting = false }
        }
    }

    private var review: some View {
        VStack(spacing: 16) {
            Image(draft.image, scale: 1, label: Text("Snap preview"))
                .resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 28))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    HStack {
                        Button("Retake", systemImage: "arrow.uturn.backward") { session.draft = nil }
                            .font(.subheadline.bold())
                            .padding(.horizontal).frame(minHeight: 46)
                            .background(.black.opacity(0.75), in: Capsule())
                        Spacer()
                        if replyTo != nil {
                            Button("Cancel", systemImage: "xmark") { dismiss() }
                                .labelStyle(.iconOnly).buttonStyle(CircleControl())
                        }
                    }.padding()
                }
            ScrollView {
                VStack(spacing: 12) {
                    if empty || (replyTo != nil && title == nil) {
                        Text("Choose a verified friend or an active group in Chats to send a photo.")
                            .foregroundStyle(Color.muted)
                        Button("Discard and open Chats") {
                            session.draft = nil
                            session.path = []
                            session.page = .chats
                        }.frame(minHeight: 44)
                    } else {
                        layout {
                            destination
                            timerMenu
                        }
                        .font(.headline)
                        if let group {
                            if let change {
                                Label(change, systemImage: "exclamationmark.circle")
                                    .font(.subheadline.bold()).foregroundStyle(.orange)
                                Text("Check recipients before sending.").font(.footnote).foregroundStyle(Color.muted)
                            } else if !group.canSend {
                                Text("Sending paused. Check group details.").foregroundStyle(.orange)
                            }
                            RecipientCount(target: group) { inspecting = true }
                        }
                        layout {
                            ForEach(Retention.allCases, id: \.self) { item in
                                option(item)
                            }
                        }
                        if let savedTimer {
                            Label("Chat timer · \(savedTimer.duration.label)", systemImage: "timer")
                                .font(.subheadline.weight(.medium))
                        }
                        let label = title.map { "Send to \($0)" } ?? "Send"
                        let details = [group?.count ?? title, policy.label, savedTimer?.duration.label]
                            .compactMap { $0 }.joined(separator: ", ")
                        Button(action: send) {
                            Label(label, systemImage: "paperplane.fill")
                                .multilineTextAlignment(.center).padding(.vertical, 8)
                        }
                        .accessibilityLabel(group == nil ? "Send" : label)
                        .accessibilityValue(details)
                        .buttonStyle(PrimaryAction()).disabled(!ready)
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: panelHeight)
        }
        .background(Color.ink.ignoresSafeArea())
        .disabled(sending)
        .sheet(isPresented: $inspecting) {
            if let prior = session.photoReview {
                GroupRecipients(reviewed: prior) { session.photoReview = $0 }
            }
        }
        .task { if replyTo == nil { await session.refresh() } }
    }

    @ViewBuilder private var destination: some View {
        let symbol = group == nil ? "person.fill" : "person.2.fill"
        if replyTo == nil {
            Menu {
                if !groups.isEmpty {
                    Section("Groups") {
                        ForEach(groups) { target in
                            Button {
                                selection = .group(target.id)
                                session.photoReview = target
                            } label: {
                                Label(target.title, systemImage: "person.2.fill")
                                Text(target.count)
                            }
                        }
                    }
                }
                Section("Friends") {
                    ForEach(friends) { friend in
                        Button(friend.groupName) {
                            selection = .direct(friend.id)
                            session.photoReview = nil
                        }
                    }
                }
            } label: {
                HStack {
                    Label(pickerLabel, systemImage: symbol).lineLimit(2)
                    Image(systemName: "chevron.down").font(.caption.bold())
                }
                .frame(maxWidth: .infinity, minHeight: 48)
                .padding(.horizontal, 10)
                .background(Color.lagoon, in: Capsule())
            }
            .accessibilityLabel(pickerLabel)
        } else if let title {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var timerMenu: some View {
        Menu {
            Button("∞") { seconds = nil }
            ForEach(1...10, id: \.self) { value in
                Button("\(value) s") { seconds = value }
            }
        } label: {
            HStack {
                Label(seconds.map { "\($0) s" } ?? "∞", systemImage: "timer")
                Image(systemName: "chevron.down").font(.caption.bold())
            }
            .frame(minWidth: 88, minHeight: 48)
            .padding(.horizontal, 10)
            .background(Color.lagoon, in: Capsule())
        }
        .accessibilityLabel("Timer").accessibilityValue(seconds.map { "\($0) s" } ?? "∞")
    }

    private func option(_ item: Retention) -> some View {
        Button { policy = item } label: {
            VStack(spacing: 6) {
                Image(systemName: item.icon).font(.title3.weight(.medium))
                Text(item.label).font(.footnote.weight(.semibold)).multilineTextAlignment(.center)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 80)
            .foregroundStyle(policy == item ? Color.glow : Color.muted)
            .background(policy == item ? Color.lagoon : .white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                if policy == item {
                    RoundedRectangle(cornerRadius: 18).strokeBorder(Color.glow, lineWidth: 1.5)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(Color.glow)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(8)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.label)
        .accessibilityAddTraits(item == policy ? .isSelected : [])
    }

    private func send() {
        guard ready, !sending else { return }
        sending = true
        Task { [friend, group, policy, seconds, savedTimer] in
            defer { sending = false }
            if let group {
                await session.sendGroup(.photo(draft.photo, seconds: seconds, retention: policy),
                                        expected: group.roster)
            } else if let friend {
                await session.sendPhoto(to: friend.id, seconds: seconds, retention: policy, expectedPolicy: savedTimer)
            }
        }
    }
}
