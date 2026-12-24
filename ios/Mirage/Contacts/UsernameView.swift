import SwiftUI

struct UsernameField: View {
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Username", text: $text)
                .textContentType(.nickname).textInputAutocapitalization(.words).autocorrectionDisabled()
                .submitLabel(.done)
                .onChange(of: text) { text = String(text.prefix(Username.maximumLength)) }
            // Joined emoji have invisible characters that earlier builds refuse.
            if !text.allSatisfy(\.isWhitespace), !Self.isValid(text) {
                Text("Some emoji and special characters don’t work in a username.").font(.footnote).foregroundStyle(Color.caution)
            }
        }
    }

    static func isValid(_ text: String) -> Bool {
        FriendLink.canCarry(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// For people who used Mirage before it had usernames.
struct UsernameView: View {
    @Environment(Session.self) private var session
    @State private var name = ""
    @State private var saving = false
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    UsernameField(text: $name).focused($typing).onSubmit(save)
                } footer: {
                    Text("Friends and people in your groups see it instead of a code. You can change it in Settings.")
                        .foregroundStyle(Color.muted)
                }
            }
            .listPage()
            .safeAreaInset(edge: .bottom) {
                Button("Continue", action: save)
                    .buttonStyle(PrimaryAction()).disabled(!UsernameField.isValid(name) || saving)
                    .padding(22)
            }
            .navigationTitle("Username")
        }
        .onAppear {
            name = session.inbox.suggestedUsername
            typing = true
        }
    }

    private func save() {
        guard !saving, UsernameField.isValid(name) else { return }
        saving = true
        Task {
            defer { saving = false }
            await session.setUsername(name)
        }
    }
}

/// Says that something worked, and closes by itself.
struct DoneMark: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let title: String
    let message: String
    let icon: String
    let close: () -> Void
    @State private var shown = false

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: icon)
                .font(.system(size: 92)).foregroundStyle(Color.glow)
                .scaleEffect(shown || still ? 1 : 0.5)
                .accessibilityHidden(true)
            Text(title).font(.largeTitle.bold())
            Text(message).foregroundStyle(Color.muted).multilineTextAlignment(.center)
            Button("Done", action: close).buttonStyle(PrimaryAction()).padding(.top, 10)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.ink.ignoresSafeArea())
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
        .sensoryFeedback(.success, trigger: shown) { $1 }
        .onAppear { withAnimation(.bouncy(duration: 0.45)) { shown = true } }
        .task {
            AccessibilityNotification.Announcement("\(title). \(message)").post()
            do { try await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 4 : 1.8)) } catch { return }
            close()
        }
    }
}
