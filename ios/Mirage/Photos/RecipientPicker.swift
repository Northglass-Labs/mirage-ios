import SwiftUI

struct RecipientPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let groups: [GroupDestination]
    let friends: [Friend]
    let selection: ConversationID?
    let chooseGroup: (GroupDestination) -> Void
    let chooseFriend: (Friend) -> Void

    private var showSections: Bool { !groups.isEmpty && !friends.isEmpty }
    private var detents: Set<PresentationDetent> {
        let count = groups.count + friends.count
        if typeSize.isAccessibilitySize || count > 6 { return [.large] }
        let headers: CGFloat = showSections ? 72 : 0
        return [.height(96 + headers + CGFloat(count) * 74)]
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Send to").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.headline)
                        .foregroundStyle(Color.glow)
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.09), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close recipients")
            }
            .padding(.leading, 24).padding(.trailing, 16).padding(.top, 20)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if showSections { section("Groups") }
                    ForEach(groups) { group in
                        row(.group(group.id), title: group.title, count: group.count) { chooseGroup(group) }
                    }
                    if showSections { section("Friends") }
                    ForEach(friends) { friend in
                        row(.direct(friend.id), title: friend.groupName) { chooseFriend(friend) }
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .presentationBackground(Color.ink)
        .presentationDragIndicator(.visible)
        .presentationDetents(detents)
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.subheadline.bold()).foregroundStyle(Color.glow)
            .padding(.leading, 8).padding(.top, 8)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ id: ConversationID, title: String, count: String? = nil,
                     choose: @escaping () -> Void) -> some View {
        let selected = id == selection
        let shape = RoundedRectangle(cornerRadius: 20)
        return Button {
            choose()
            dismiss()
        } label: {
            HStack(spacing: 10) {
                if count != nil {
                    Image(systemName: "person.2.fill").font(.title3)
                        .foregroundStyle(Color.glow)
                        .frame(width: 46, height: 46)
                        .background(Color.glow.opacity(0.14), in: Circle())
                        .padding(4)
                } else {
                    Initials(name: title)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if let count { Text(count).font(.subheadline).foregroundStyle(Color.muted) }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(selected ? Color.glow : Color.muted.opacity(0.6))
            }
            .padding(.leading, 6).padding(.trailing, 16).padding(.vertical, 6)
            .background(selected ? Color.lagoon : .white.opacity(0.065), in: shape)
            .overlay { if selected { shape.strokeBorder(Color.glow, lineWidth: 1.5) } }
            .contentShape(shape)
        }
        .accessibilityLabel(title)
        .accessibilityValue(count ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
