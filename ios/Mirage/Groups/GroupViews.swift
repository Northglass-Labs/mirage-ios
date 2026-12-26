import SwiftUI

struct GroupIcon: View {
    let emoji: String?
    var diameter: CGFloat = 46

    var body: some View {
        Group {
            if let emoji {
                Text(verbatim: emoji).font(.system(size: diameter * 0.54))
            } else {
                Image(systemName: "person.3.fill").font(.system(size: diameter * 0.39, weight: .medium))
            }
        }
        .foregroundStyle(Color.blush)
        .frame(width: diameter, height: diameter)
        .background(LinearGradient(colors: [.violet, .dusk], startPoint: .topLeading,
                                   endPoint: .bottomTrailing), in: Circle())
        .padding(4)
        .accessibilityHidden(true)
    }
}

/// The icon, with a way to choose another.
struct GroupIconButton: View {
    let emoji: String?
    var diameter: CGFloat = 46
    let choose: (String?) -> Void
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            GroupIcon(emoji: emoji, diameter: diameter)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: emoji == nil ? "plus" : "pencil").font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(Color.onGlow)
                        .frame(width: 23, height: 23)
                        .background(Color.glow, in: Circle())
                        .overlay { Circle().strokeBorder(Color.ink, lineWidth: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Group icon").accessibilityValue(emoji ?? "No emoji")
        .accessibilityHint("Choose an emoji")
        .sheet(isPresented: $choosing) {
            EmojiPanel(title: "Group Icon", current: emoji, remove: emoji == nil ? nil : { pick(nil) }) { pick($0) }
        }
    }

    private func pick(_ emoji: String?) {
        choosing = false
        choose(emoji)
    }
}

extension GroupChange.Operation {
    var label: String {
        switch self {
        case .create: "Creating…"
        case .replace: "Adding…"
        case .remove: "Removing…"
        case .leave: "Leaving…"
        case .close: "Closing…"
        }
    }
}

struct GroupDetailsView: View {
    @Environment(Session.self) private var session
    let id: UUID
    @State private var ending = false
    @State private var submitting: GroupChange.Operation?
    @State private var choosingTimer = false

    private var summary: GroupSummary? { session.inbox.groups.first { $0.id == id } }
    private var title: String { summary?.title ?? "Group" }

    var body: some View {
        Group {
            if let group = session.destination(for: id)?.details {
                List { sections(group) }.scrollContentBackground(.hidden)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.paper.ignoresSafeArea())
        .navigationTitle("Group Details").navigationBarTitleDisplayMode(.inline)
        .onAppear { session.sync() }
        .sheet(isPresented: $choosingTimer) { ChatTimer(thread: .group(id)) }
        #if DEBUG
        .task {
            guard SyntheticScenario.opened == "grouptimer" else { return }
            // The sheet keeps the group that it opens with.
            while session.destination(for: id) == nil { do { try await Task.sleep(for: .milliseconds(100)) } catch { return } }
            choosingTimer = true
        }
        #endif
    }

    @ViewBuilder private func sections(_ group: GroupDetails) -> some View {
        let pending = submitting ?? group.pending, creator = group.creator?.isMe == true
        Section {
            VStack(spacing: 10) {
                if group.active {
                    GroupIconButton(emoji: summary?.emoji, diameter: 84) { emoji in
                        Task { await session.setGroupIcon(emoji, for: id) }
                    }
                } else {
                    GroupIcon(emoji: summary?.emoji, diameter: 84)
                }
                Text(title).font(.title.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                Text(group.members.count == 1 ? "1 member" : "\(group.members.count) members").foregroundStyle(Color.muted)
            }
            .frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)

        if !group.active {
            Section {
                Label("Archived Group", systemImage: "archivebox")
                Text("These were the members when you last had access. Earlier messages keep their timers.")
                    .foregroundStyle(Color.muted)
            }
        } else if let pending {
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(group.removing.map { "Removing \(group.name($0))…" } ?? pending.label)
                }
                if submitting == nil { Button("Try Again") { session.sync() } }
            } footer: { Text("The member list changes once this is confirmed.").foregroundStyle(Color.muted) }
        }

        Section {
            ForEach(group.members) { person in
                if person.isMe || !group.active {
                    MemberRow(person: person)
                } else {
                    NavigationLink(value: Screen.member(group: id, peer: person.id)) { MemberRow(person: person) }
                }
            }
            if creator, group.active {
                Button("Add Members", systemImage: "person.badge.plus") { session.path.append(.addMembers(id)) }
                    .disabled(pending != nil || !group.canAddMembers || group.members.count >= (session.inbox.groupCapacity ?? 0))
            }
        } header: { Text("Members") } footer: { limits(group, creator: creator, busy: pending != nil).foregroundStyle(Color.muted) }

        if group.active {
            Section {
                ValueRow(title: "Chat Timer", value: session.destination(for: id)?.timerLabel ?? "") { choosingTimer = true }
                .disabled(session.destination(for: id)?.timerAudience == nil)
            }
            Section {
                Button(creator ? "Close Group" : "Leave Group", role: .destructive) { ending = true }
                    .disabled(pending != nil)
                    .tint(.glow)
                    .confirmationDialog(creator ? "Close this group for everyone?" : "Leave \(title)?",
                                        isPresented: $ending, titleVisibility: .visible) {
                        Button(creator ? "Close Group" : "Leave Group", role: .destructive) { end(group, creator: creator) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(creator ? "No one will be able to send new messages. Earlier copies keep their timers."
                                     : "Once confirmed, you won’t get new messages. Earlier deliveries can still arrive.")
                    }
                    .systemButtons()
            }
        }
    }

    @ViewBuilder private func limits(_ group: GroupDetails, creator: Bool, busy: Bool) -> some View {
        if group.active, !busy {
            if !creator {
                if let creator = group.creator { Text("Only \(creator.name) can add or remove people.") }
            } else if let capacity = session.inbox.groupCapacity, group.members.count >= capacity {
                Text("This group has reached its limit of \(capacity) people.")
            } else if session.inbox.groupCapacity == nil || group.roster.unavailablePolicy != nil {
                Text("You can add people once Mirage has connected.")
            } else if !group.canAddMembers {
                Text(group.keyProblem == .different ? "Remove the member with a different key before adding people."
                                                    : "Verify the safety number that changed before adding people.")
            }
        }
    }

    private func end(_ group: GroupDetails, creator: Bool) {
        guard submitting == nil, session.active else { return }
        guard group.roster == session.destination(for: id)?.details.roster else {
            session.alert = "This group changed. Review the current members and try again."
            return
        }
        submitting = creator ? .close : .leave
        session.work {
            defer { submitting = nil }
            do {
                if creator { try await session.groups.close(id, expected: group.roster) }
                else { try await session.groups.leave(id, expected: group.roster) }
                await session.apply(StoreChange(groups: true))
            } catch {
                let waits = await session.awaitsChange(of: id)
                await session.refresh()
                if session.path.last == .groupDetails(id), !waits {
                    session.alert = "Couldn’t confirm this change. Review the current members and try again."
                }
            }
        }
    }
}

private struct MemberRow: View {
    let person: GroupDetails.Person

    var body: some View {
        HStack(spacing: 12) {
            Initials(name: person.localName ?? person.name, diameter: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(person.name)
                    if person.compared, !person.isMe {
                        Image(systemName: "checkmark.seal.fill").font(.footnote).foregroundStyle(Color.glow)
                            .accessibilityLabel("Verified")
                    }
                }
                if let note = person.keyNote {
                    Text(note).font(.subheadline).foregroundStyle(Color.caution)
                }
            }
            Spacer(minLength: 0)
            if person.creator { Text("Creator").font(.subheadline).foregroundStyle(Color.muted) }
        }
        .accessibilityElement(children: .combine)
    }
}
