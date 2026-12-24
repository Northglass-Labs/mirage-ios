import SwiftUI

struct RecipientPicker: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let groups: [GroupDestination]
    let friends: [Friend]
    let selection: ConversationID?
    let choseStory: Bool
    let chooseStory: () -> Void
    let chooseGroup: (GroupDestination) -> Void
    let chooseFriend: (Friend) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("Story") {
                    myStory
                    NavigationLink { StoryAudienceView() } label: { LabeledContent("Who Can See It", value: session.shelf.choiceLabel) }
                }
                if !groups.isEmpty {
                    Section("Groups") {
                        ForEach(groups) { group in
                            row(.group(group.id), title: group.title, group: group) { chooseGroup(group) }
                        }
                    }
                }
                if !friends.isEmpty {
                    Section("Friends") {
                        ForEach(friends) { friend in
                            row(.direct(friend.id), title: friend.groupName) { chooseFriend(friend) }
                        }
                    }
                }
            }
            .listPage()
            .navigationTitle("Send To").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() } } }
        }
        .presentationDetents(typeSize.isAccessibilitySize || groups.count + friends.count > 3 ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var myStory: some View {
        let obstacle = session.storyObstacle
        return Button {
            chooseStory()
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.stack.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.onGlow)
                    .frame(width: 40, height: 40).background(Color.glow, in: Circle()).padding(4)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("My Story")
                    Text(obstacle ?? "\(session.shelf.audienceLabel), for 24 hours").font(.subheadline).foregroundStyle(Color.muted)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if choseStory { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.glow) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(obstacle != nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(choseStory ? .isSelected : [])
    }

    private func row(_ id: ConversationID, title: String, group: GroupDestination? = nil,
                     choose: @escaping () -> Void) -> some View {
        let selected = id == selection
        return Button {
            choose()
            dismiss()
        } label: {
            HStack(spacing: 12) {
                if let group {
                    GroupIcon(emoji: group.emoji, diameter: 40)
                } else {
                    Initials(name: title, diameter: 40)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let group { Text(group.count).font(.subheadline).foregroundStyle(Color.muted) }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.glow) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(group?.count ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
