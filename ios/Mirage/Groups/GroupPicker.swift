import SwiftUI

struct GroupPicker: View {
    @Environment(Session.self) private var session
    @State private var name = ""
    @State private var selection = Set<Card>()
    @State private var submitting = false
    @FocusState private var naming: Bool
    var id: UUID?

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var group: GroupDetails? { id.flatMap(session.details(for:)) }
    private var options: [Friend] {
        let current = Set(group?.members.map(\.id) ?? [])
        return session.inbox.friends.filter { !current.contains($0.id) }.sorted {
            if $0.verified != $1.verified { return $0.verified }
            return $0.groupName.localizedStandardCompare($1.groupName) == .orderedAscending
        }
    }

    private var chosen: [Friend] { options.filter { selection.contains($0.card) && $0.verified } }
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
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if id == nil {
                    HStack(spacing: 12) {
                        GroupIcon()
                        TextField("Group name", text: $name, prompt: Text("Group name").foregroundStyle(Color.muted))
                            .font(.title3.bold()).focused($naming).submitLabel(.done)
                            .autocorrectionDisabled()
                            .padding(.vertical, 12)
                    }
                    .padding(10).background(Color.lagoon.opacity(0.58), in: .rect(cornerRadius: 22))
                    if title.utf8.count > 128 {
                        Text("Choose a shorter name. Group names can use up to 128 bytes.")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                    if !submitting && (session.creatingGroup || !session.inbox.creatingGroups.isEmpty) {
                        Label("Waiting for your last group to be confirmed. Check Chats for updates.", systemImage: "clock")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    if let capacity = session.inbox.groupCapacity {
                        Text("\(people.count) of \(capacity) people").font(.headline).foregroundStyle(Color.glow)
                    } else {
                        Button("Check group limit", systemImage: "arrow.clockwise") { session.sync() }
                            .frame(minHeight: 44)
                        Text("Connect to check the group size limit before choosing friends.")
                    }
                    if !chosen.isEmpty || group != nil {
                        Text(people.formatted(.list(type: .and))).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(id == nil ? "Choose at least two verified friends. Everyone will see the group name."
                                    : "New members will only see future messages and photos.")
                        .font(.subheadline).foregroundStyle(Color.muted)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Friends").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    ForEach(options) { friend in
                        let selected = selection.contains(friend.card)
                        Button {
                            naming = false
                            if selected { selection.remove(friend.card) }
                            else { selection.insert(friend.card) }
                        } label: {
                            HStack(spacing: 12) {
                                Initials(name: friend.name)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(friend.groupName).font(.headline)
                                    if !friend.verified {
                                        Text(friend.state).font(.subheadline).foregroundStyle(Color.muted)
                                    }
                                }
                                Spacer()
                                Image(systemName: !friend.verified ? "lock" : selected ? "checkmark.circle.fill" : "circle")
                                    .font(.title2).foregroundStyle(selected ? Color.glow : Color.muted)
                                    .contentTransition(.identity)
                            }
                            .frame(minHeight: 58).contentShape(Rectangle())
                        }
                        .buttonStyle(SelectionStyle())
                        .accessibilityLabel(friend.groupName).accessibilityValue(friend.state)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .disabled(!friend.verified || (atLimit && !selected))
                    }
                    if options.isEmpty {
                        Text("Add and verify a friend from Chats first.").foregroundStyle(Color.muted)
                    }
                }
            }
            .padding(22)
            .disabled(submitting)
            .onChange(of: options.filter(\.verified).map(\.card)) { _, available in
                selection.formIntersection(available)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Button(submitting ? (id == nil ? "Creating…" : "Adding…") :
                    (id == nil ? "Create group" : "Add to group")) { submit() }
                .buttonStyle(PrimaryAction()).disabled(!ready)
                .padding(.horizontal, 22).padding(.vertical, 8).background(Color.ink)
        }
        .background(Color.ink.ignoresSafeArea())
        .navigationTitle(id == nil ? "New group" : "Add members")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { session.sync() }
    }

    // Unverified contacts are unavailable, but the reason must still be legible.
    private struct SelectionStyle: ButtonStyle {
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.foregroundStyle(enabled ? .white : Color.muted)
                .opacity(configuration.isPressed ? 0.65 : 1)
        }
    }

    private func submit() {
        guard ready else { return }
        let label = title, selected = chosen.map(\.id), destination = session.path
        let roster = group?.roster
        submitting = true
        naming = false
        if id == nil { session.creatingGroup = true }
        Task {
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
                    result = try await session.groups.create(title: label, peers: selected)
                }
                await session.refresh()
                guard session.active, session.path == destination else { return }
                if id != nil { session.path.removeLast() }
                else { session.path = [.conversation(.group(result))] }
            } catch {
                await session.refresh()
                guard session.active, session.path == destination else { return }
                if group?.pending != nil || !session.inbox.creatingGroups.isEmpty {
                    session.path.removeLast()
                } else {
                    session.alert = "Couldn’t confirm the group. Check your connection, the group limit and your friends’ verification."
                }
            }
        }
    }
}
