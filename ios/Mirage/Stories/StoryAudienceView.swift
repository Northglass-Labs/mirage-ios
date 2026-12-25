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
                // Chosen, but in gray as long as they can't get it.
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
        case .included, .excluded, .connecting: nil
        case .needsUpdate: "Needs to update Mirage first"
        case .changed: "Safety number changed"
        }
    }
}
