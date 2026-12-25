import SwiftUI

struct SettingsView: View {
    @Environment(Session.self) private var session
    @State private var naming = false
    @State private var name = ""
    @State private var choosing = false
    @AppStorage(Appearance.key) private var appearance = Appearance.system

    var body: some View {
        List {
            Section {
                ValueRow(title: "Username", value: session.inbox.username ?? "") {
                    name = session.inbox.username ?? ""
                    naming = true
                }
            } footer: { Text("Friends and people in your groups see it, unless they gave you a nickname.").foregroundStyle(Color.muted) }
            Section {
                ValueRow(title: "Default Reaction", value: session.inbox.defaultReaction) { choosing = true }
            } footer: { Text("Double-tap a message, photo or video in a chat to react with it.").foregroundStyle(Color.muted) }
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue) }
                }
            } footer: { Text("System follows this iPhone’s setting. The camera is always dark.").foregroundStyle(Color.muted) }
            Section {
                NavigationLink(value: Screen.storyAudience) {
                    LabeledContent("Who Can See My Story", value: session.shelf.choiceLabel)
                }
                Toggle("Show New Stories in Chats", isOn: story(\.hidesInChats))
            } header: { Text("Stories") }
            Section {
                Toggle("Show When I View Stories", isOn: story(\.hidesViews))
            } footer: { Text("If you turn this off, you won’t see who viewed yours either.").foregroundStyle(Color.muted) }
        }
        .listPage()
        #if DEBUG
        .onAppear {
            if SyntheticScenario.opened == "username" { naming = true }
            if SyntheticScenario.opened == "emoji" { choosing = true }
        }
        #endif
        .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
        .tint(.glow)
        .alert("Username", isPresented: $naming) {
            UsernameField(text: $name)
            Button("Save") { Task { await session.setUsername(name) } }.disabled(!UsernameField.isValid(name))
            Button("Cancel", role: .cancel) {}
        } message: { Text("Use up to \(Username.maximumLength) characters.") }
        .systemButtons()
        .sheet(isPresented: $choosing) {
            EmojiPanel(title: "Default Reaction", current: session.inbox.defaultReaction) { emoji in
                choosing = false
                Task { await session.setDefaultReaction(emoji) }
            }
        }
    }

    /// On means that nothing is hidden.
    private func story(_ hidden: WritableKeyPath<StorySettings, Bool> & Sendable) -> Binding<Bool> {
        Binding { !session.shelf.settings[keyPath: hidden] } set: { shown in
            Task { await session.changeStorySettings { $0[keyPath: hidden] = !shown } }
        }
    }
}
