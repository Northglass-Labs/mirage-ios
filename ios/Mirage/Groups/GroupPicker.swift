import SwiftUI

struct GroupPicker: View {
    @Environment(Session.self) private var session
    @State private var name = ""
    @State private var icon: String?
    @State private var selection = Set<Card>()
    @State private var submitting = false
    @FocusState private var naming: Bool
    var id: UUID?

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var group: GroupDetails? { id.flatMap(session.details(for:)) }
    private var options: [Friend] {
        let current = Set(group?.members.map(\.id) ?? [])
        return session.inbox.friends.filter { !current.contains($0.id) }.sorted {
            if $0.canSend != $1.canSend { return $0.canSend }
            return $0.groupName.localizedStandardCompare($1.groupName) == .orderedAscending
        }
    }

    private var chosen: [Friend] { options.filter { selection.contains($0.card) && $0.canSend } }
    private var people: [String] { (group?.members.map(\.name) ?? ["You"]) + chosen.map(\.groupName) }
    private var atLimit: Bool { people.count >= (session.inbox.groupCapacity ?? 0) }
    private var ready: Bool {
        guard session.active, !submitting, let limit = session.inbox.groupCapacity, people.count <= limit,
              chosen.count == selection.count else { return false }
        if id != nil {
            return group?.canAddMembers == true && !chosen.isEmpty
        }
        return GroupService.validTitle(title) && chosen.count >= 2 && !session.creatingGroup &&
            session.inbox.creatingGroups.isEmpty
    }

    var body: some View {
        List {
            if id == nil {
                Section {
                    HStack(spacing: 12) {
                        GroupIconButton(emoji: icon) { icon = $0 }
                        TextField("Group Name", text: $name)
                            .font(.title3.weight(.semibold)).focused($naming).submitLabel(.done)
                            .autocorrectionDisabled()
                    }
                    if !submitting && (session.creatingGroup || !session.inbox.creatingGroups.isEmpty) {
                        Label("Waiting for your last group to be confirmed. Check Chats for updates.", systemImage: "clock")
                    }
                } footer: {
                    if title.utf8.count > 128 {
                        Text("Choose a shorter name. Group names can use up to 128 bytes.").foregroundStyle(Color.caution)
                    } else {
                        Text("Everyone will see the group’s name and icon.").foregroundStyle(Color.muted)
                    }
                }
            }
            if session.inbox.groupCapacity == nil {
                Section {
                    Button("Check Group Limit", systemImage: "arrow.clockwise") { session.sync() }
                } footer: { Text("Connect to check the group size limit before choosing friends.").foregroundStyle(Color.muted) }
            }
            Section {
                ForEach(options, content: row)
                if options.isEmpty {
                    Text("Connect with a friend from Chats first.").foregroundStyle(Color.muted)
                }
            } header: {
                HStack {
                    Text("Friends")
                    Spacer()
                    if let capacity = session.inbox.groupCapacity { Text("\(people.count) of \(capacity) people") }
                }
            } footer: {
                Group {
                    if let group {
                        Text("New members will only see future messages and photos. Already in this group: \(group.members.map(\.name).formatted(.list(type: .and))).")
                    } else {
                        Text("Choose at least two friends.")
                    }
                }
                .foregroundStyle(Color.muted)
            }
        }
        .listPage()
        .disabled(submitting)
        .onChange(of: options.filter(\.canSend).map(\.card)) { _, available in
            selection.formIntersection(available)
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if submitting { ProgressView().accessibilityLabel(id == nil ? "Creating" : "Adding") }
                else { Button(id == nil ? "Create" : "Add", action: submit).disabled(!ready) }
            }
        }
        .navigationTitle(id == nil ? "New Group" : "Add Members")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { session.sync() }
        #if DEBUG
        .task {
            guard SyntheticScenario.opened == "picked" else { return }
            name = "Lake trip"
            selection = Set(options.filter(\.canSend).prefix(2).map(\.card))
        }
        #endif
    }

    private func row(_ friend: Friend) -> some View {
        let selected = selection.contains(friend.card)
        return Button {
            naming = false
            if selected { selection.remove(friend.card) }
            else { selection.insert(friend.card) }
        } label: {
            HStack(spacing: 12) {
                Initials(name: friend.name, diameter: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(friend.groupName)
                    // Someone who can’t be chosen stays in the list, with the reason.
                    if !friend.canSend { Text(friend.state).font(.subheadline) }
                }
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.glow) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RowStyle())
        .accessibilityLabel(friend.groupName).accessibilityValue(friend.state)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!friend.canSend || (atLimit && !selected))
    }

    /// Doesn't fade someone who can't be chosen, so the reason stays legible.
    private struct RowStyle: ButtonStyle {
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.foregroundStyle(enabled ? Color.primary : .muted)
                .opacity(configuration.isPressed ? 0.65 : 1)
        }
    }

    private func submit() {
        guard ready else { return }
        let label = title, emoji = icon, selected = chosen.map(\.id), destination = session.path
        let roster = group?.roster
        submitting = true
        naming = false
        if id == nil { session.creatingGroup = true }
        session.work {
            defer {
                submitting = false
                if id == nil { session.creatingGroup = false }
            }
            do {
                let result: UUID
                if let roster {
                    let existing = roster.members.map(\.id).filter { $0 != session.inbox.card?.id }
                    try await session.groups.replace(roster, peers: existing + selected)
                    result = roster.id
                } else {
                    result = try await session.groups.create(title: label, icon: emoji, peers: selected)
                }
                await session.refresh()
                // Also after Mirage was left. The form would still be there on the return, ready to make a second group.
                guard session.path == destination else { return }
                if id != nil { session.path.removeLast() }
                else { session.path = [.conversation(.group(result))] }
            } catch {
                await session.refresh()
                // While Mirage is left, the refresh loads nothing, so ask the store.
                let waits = if let id { await session.awaitsChange(of: id) } else { await session.awaitsNewGroup() }
                guard session.path == destination else { return }
                if waits { session.path.removeLast() }
                else {
                    session.report("Couldn’t confirm the group. Check your connection, the group limit and your friends’ verification.")
                }
            }
        }
    }
}
