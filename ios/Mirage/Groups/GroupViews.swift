import SwiftUI

struct GroupIcon: View {
    let emoji: String?
    var highlighted = false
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
        .background(LinearGradient(colors: [.violet, .lagoon], startPoint: .topLeading,
                                   endPoint: .bottomTrailing), in: Circle())
        .padding(4)
        .overlay { if highlighted { Circle().strokeBorder(Color.glow, lineWidth: 2) } }
        .accessibilityHidden(true)
    }
}

/// The icon, with a way to choose another.
struct GroupIconButton: View {
    let emoji: String?
    let choose: (String?) -> Void
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            GroupIcon(emoji: emoji)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: emoji == nil ? "plus" : "pencil").font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(Color.ink)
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
            EmojiPanel(title: "Group icon", current: emoji, remove: emoji == nil ? nil : { pick(nil) }) { pick($0) }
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
    @State private var confirm: Decision?
    @State private var submitting: Decision?
    @State private var editing: GroupDetails.Person?
    @State private var localName = ""

    private struct Decision {
        let roster: GroupAudience
        let operation: GroupChange.Operation
        let target: GroupDetails.Person?
        let label: String
    }

    private var summary: GroupSummary? { session.inbox.groups.first { $0.id == id } }
    private var title: String { summary?.title ?? "Group" }
    private var busy: Bool { submitting != nil || session.details(for: id)?.pending != nil }

    var body: some View {
        ScrollView {
            if let group = session.details(for: id) {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 12) {
                        if group.active {
                            GroupIconButton(emoji: summary?.emoji) { emoji in
                                Task { await session.setGroupIcon(emoji, for: id) }
                            }
                        } else {
                            GroupIcon(emoji: summary?.emoji)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(.title.bold())
                            Text(group.members.count == 1 ? "1 member" : "\(group.members.count) members")
                                .foregroundStyle(Color.muted)
                        }
                    }
                    if !group.active {
                        Label("Archived group", systemImage: "archivebox").foregroundStyle(Color.muted)
                        Text("These were the members when you last had access. Earlier messages keep their timers.")
                    } else if let operation = submitting?.operation ?? group.pending {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(operation.label, systemImage: "clock").foregroundStyle(Color.glow)
                            if let peer = submitting?.target?.id ?? group.removing {
                                Text("Waiting for confirmation to remove \(group.name(peer)).")
                                    .font(.subheadline).foregroundStyle(Color.muted)
                            } else {
                                Text("Waiting for confirmation. The member list hasn’t changed yet.")
                                    .font(.subheadline).foregroundStyle(Color.muted)
                            }
                            if submitting == nil {
                                Button("Try syncing again", systemImage: "arrow.clockwise") { session.sync() }
                                    .frame(minHeight: 44)
                            }
                        }
                    } else if let creator = group.creator {
                        if !creator.isMe {
                            Text("\(creator.name) added you. Only the creator can add or remove people.")
                                .foregroundStyle(Color.muted)
                        }
                        if group.needsChecks {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("Before you can send, verify each person below once.", systemImage: "checkmark.shield")
                                    .font(.headline).foregroundStyle(Color.glow)
                                Text("It proves that messages really go to them, with nobody in between. Tap **Verify in group** when you’re together or on a call.")
                                    .foregroundStyle(Color.muted)
                            }
                        }
                    }

                    let unchecked = group.members.filter { !$0.canSend && group.active }
                    if !unchecked.isEmpty {
                        section("Needs verification", people: unchecked, group: group)
                    }
                    section(unchecked.isEmpty ? "Members" : "Other members",
                            people: group.members.filter { $0.canSend || !group.active }, group: group)

                    if group.active {
                        controls(group).disabled(busy)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            } else { ProgressView() }
        }
        .background(Color.ink.ignoresSafeArea())
        .navigationTitle("Group details").navigationBarTitleDisplayMode(.inline)
        .onAppear { session.sync() }
        .alert("\(confirm?.label ?? "Confirm change")?",
               isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
               presenting: confirm) { choice in
            Button(choice.label, role: .destructive) { submit(choice) }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(choice.operation == .close
                 ? "No one will be able to send new messages. Earlier copies keep their timers."
                 : "Once confirmed, \(choice.target?.name ?? "you") won’t get new messages. Earlier deliveries can still arrive.")
        }
        .alert("Name on this iPhone", isPresented: Binding(get: { editing != nil },
               set: { if !$0 { editing = nil } }), presenting: editing) { person in
            TextField("Local name", text: $localName)
                .autocorrectionDisabled()
            Button("Save") { save(person) }
                .disabled(localName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Only you can see this name.") }
    }

    private func section(_ heading: String, people: [GroupDetails.Person], group: GroupDetails) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(heading).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(people) { person in
                    if person.id != people.first?.id { Divider().padding(.leading, 66) }
                    member(person, group: group)
                }
            }
            .padding(.horizontal, 12)
            .background(Color.lagoon.opacity(0.46), in: .rect(cornerRadius: 22))
        }
    }

    private func member(_ person: GroupDetails.Person, group: GroupDetails) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Initials(name: person.localName ?? person.name)
                VStack(alignment: .leading, spacing: 3) {
                    Text(person.name).font(.headline)
                    if person.creator {
                        Label("Creator", systemImage: "crown.fill").foregroundStyle(Color.glow)
                    }
                    if group.active && !person.isMe {
                        Text(person.status).foregroundStyle(person.changed ? .orange : Color.muted)
                    }
                }
                .font(.subheadline)
                Spacer(minLength: 0)
                if group.active && !person.isMe && group.creator?.isMe == true {
                    Button {
                        confirm = Decision(roster: group.roster, operation: .remove,
                                           target: person, label: "Remove \(person.name)")
                    } label: {
                        Image(systemName: "person.badge.minus").font(.title3)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Remove member").accessibilityValue(person.name)
                    .disabled(busy)
                }
            }
            if person.review != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { actions(person) }
                    VStack(alignment: .leading) { actions(person) }
                }
                .font(.subheadline.bold()).disabled(busy)
            }
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder private func actions(_ person: GroupDetails.Person) -> some View {
        if !person.canSend || person.waiting {
            Button(person.canSend ? "Review verification" : "Verify in group", systemImage: "checkmark.shield") {
                session.path.append(.groupVerification(group: id, peer: person.id))
            }
            .accessibilityValue(person.name)
            .frame(minHeight: 44)
        }
        if !person.friend {
            Button("Edit local name", systemImage: "pencil") {
                localName = person.localName ?? ""
                editing = person
            }
            .accessibilityValue(person.name)
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder private func controls(_ group: GroupDetails) -> some View {
        let creator = group.creator?.isMe == true
        if creator {
            let capacity = session.inbox.groupCapacity
            let full = group.members.count >= (capacity ?? 0)
            Button("Add members", systemImage: "person.badge.plus") {
                session.path.append(.addMembers(id))
            }
            .buttonStyle(PrimaryAction())
            .disabled(full || !group.canAddMembers)
            if busy {
                EmptyView()
            } else if let capacity, full {
                Text("This group has reached its limit of \(capacity) people.").foregroundStyle(Color.muted)
            } else if capacity == nil || group.roster.unavailablePolicy != nil {
                Text("Sync the group limit and timer before adding people.").foregroundStyle(Color.muted)
            } else if !group.canAddMembers {
                Text("Connect with each current member as a friend before adding people.").foregroundStyle(Color.muted)
            }
        }
        Button(creator ? "Close group" : "Leave group", role: .destructive) {
            confirm = Decision(roster: group.roster, operation: creator ? .close : .leave,
                               target: nil, label: creator ? "Close for everyone" : "Leave \(title)")
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    private func submit(_ choice: Decision) {
        guard !busy, session.active else { return }
        guard choice.roster == session.details(for: id)?.roster else {
            session.alert = "This group changed. Review the current members and try again."
            return
        }
        submitting = choice
        Task {
            defer { submitting = nil }
            do {
                if let target = choice.target {
                    try await session.groups.remove(target.id, from: choice.roster)
                } else if choice.operation == .close {
                    try await session.groups.close(id, expected: choice.roster)
                } else {
                    try await session.groups.leave(id, expected: choice.roster)
                }
                await session.refresh()
            } catch {
                await session.refresh()
                if session.path.last == .groupDetails(id), session.details(for: id)?.pending == nil {
                    session.alert = "Couldn’t confirm this change. Review the current members and try again."
                }
            }
        }
    }

    private func save(_ person: GroupDetails.Person) {
        let label = String(localName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(45))
        guard !label.isEmpty, let review = person.review else { return }
        Task {
            do {
                try await session.pairing.vault.transaction { state in
                    let proof = review.proof
                    guard state.contacts[person.id]?.isFriend == false,
                          try state.review(for: proof.recipient.card, in: proof.groupID) == review else {
                        throw Pairing.Failure.identityChanged
                    }
                    if state.friendNames == nil { state.friendNames = [:] }
                    state.friendNames?[person.id] = label
                }
            } catch { session.alert = "Couldn’t save this name. Check the current members and try again." }
            await session.refresh()
        }
    }
}
