import SwiftUI

extension StoryShelf {
    var audienceLabel: String { audience == 1 ? "1 friend" : "\(audience) friends" }
    var choiceLabel: String { excluded == 0 ? "All friends" : audience == 0 ? "No one" : "All except \(excluded)" }
}

/// Everyone gets your stories until you leave them out.
struct StoryAudienceView: View {
    @Environment(Session.self) private var session

    private var people: [(friend: Friend, access: StoryAccess)] {
        session.shelf.readers.compactMap { reader in session.friend(reader.id).map { ($0, reader.access) } }.sorted {
            $0.friend.name.localizedStandardCompare($1.friend.name) == .orderedAscending
        }
    }

    var body: some View {
        let people = people
        List {
            if !people.isEmpty {
                Section {
                    ForEach(people, id: \.friend.id) { row($0.friend, $0.access) }
                } header: { Text(session.shelf.audienceLabel) } footer: {
                    Text("People you leave out aren’t told.").foregroundStyle(Color.muted)
                }
            }
        }
        .listPage()
        .overlay { if people.isEmpty { ContentUnavailableView("No Friends Yet", systemImage: "person.2") } }
        .navigationTitle("Who Can See My Story").navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ friend: Friend, _ access: StoryAccess) -> some View {
        Button {
            Task {
                await session.changeStorySettings {
                    if access == .excluded { $0.excluded.remove(friend.id) } else { $0.excluded.insert(friend.id) }
                }
            }
        } label: {
            HStack(spacing: 12) {
                Initials(name: friend.name, diameter: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: friend.name)
                    if let note = access.note { Text(note).font(.footnote).foregroundStyle(Color.muted) }
                }
                .multilineTextAlignment(.leading)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                Spacer(minLength: 8)
                // Chosen, but in gray until the note is dealt with.
                Image(systemName: access == .excluded ? "circle" : "checkmark.circle.fill").font(.title2)
                    .foregroundStyle(access == .included ? Color.glow : .muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(access == .excluded ? [] : .isSelected)
    }
}

private extension StoryAccess {
    var note: String? {
        switch self {
        case .included, .excluded: nil
        case .needsUpdate: "Needs to update Mirage first"
        case .changed: "Safety number changed"
        }
    }
}

struct StorySettingsView: View {
    @Environment(Session.self) private var session

    var body: some View {
        List {
            Section {
                NavigationLink(value: Screen.storyAudience) {
                    LabeledContent("Who Can See My Story", value: session.shelf.choiceLabel)
                }
            }
            Section {
                Toggle("Show When I View Stories", isOn: binding(\.hidesViews))
            } footer: {
                Text("If you turn this off, you won’t see who viewed yours either.").foregroundStyle(Color.muted)
            }
            Section {
                Toggle("Show New Stories in Chats", isOn: binding(\.hidesInChats))
            }
        }
        .listPage()
        .navigationTitle("Story Settings").navigationBarTitleDisplayMode(.inline)
    }

    /// On means that nothing is hidden.
    private func binding(_ hidden: WritableKeyPath<StorySettings, Bool> & Sendable) -> Binding<Bool> {
        Binding { !session.shelf.settings[keyPath: hidden] } set: { shown in
            Task { await session.changeStorySettings { $0[keyPath: hidden] = !shown } }
        }
    }
}
