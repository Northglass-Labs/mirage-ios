import SwiftUI

struct SetupView: View {
    @Environment(Session.self) private var session
    @State private var code = ""
    @State private var submitting = false
    @State private var message: String?
    @FocusState private var editing: Bool

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    ZStack(alignment: .top) {
                        Horizon().mask(LinearGradient(colors: [.clear, .white],
                                                      startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.16)))
                        Wordmark().padding(.top, 30)
                    }
                    .frame(height: max(205, geometry.size.height * 0.51))
                    VStack(alignment: .leading, spacing: 12) {
                        Text(session.inbox.pendingInvite ? "Finish setup" : "Enter your invite")
                            .font(.largeTitle.bold()).tracking(-0.9)
                        Text(session.inbox.pendingInvite
                             ? "Retry with the invite saved on this iPhone."
                             : "Use your one-time code to join Mirage.")
                            .foregroundStyle(Color.muted)
                        if !session.inbox.pendingInvite {
                            HStack(spacing: 8) {
                                Image(systemName: "key").foregroundStyle(Color.muted)
                                SecureField("Invite code", text: $code)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled().focused($editing)
                                    .submitLabel(.go).onSubmit { submit() }
                                PasteButton(payloadType: String.self) { values in
                                    code = values.first ?? ""
                                }
                                .tint(Color.lagoon).foregroundStyle(Color.glow)
                            }
                            .padding(.horizontal, 14).frame(minHeight: 60)
                            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).stroke(
                                editing ? Color.glow : .white.opacity(0.17)))
                            .padding(.top, 14)
                        }
                        if let message {
                            Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        Button(action: submit) {
                            if submitting { ProgressView().tint(.ink) }
                            else {
                                HStack {
                                    Text(session.inbox.pendingInvite ? "Retry setup" : "Continue")
                                    Image(systemName: "arrow.right")
                                }
                            }
                        }
                        .buttonStyle(PrimaryAction()).padding(.top, 6)
                        .disabled(submitting || (!session.inbox.pendingInvite && code.isEmpty))
                        Label("Keep a passcode on this iPhone to protect your photos.", systemImage: "lock")
                            .font(.footnote).foregroundStyle(Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 14)
                    }
                    .padding(.horizontal, 28).padding(.bottom, 28)
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onChange(of: session.active) { if !session.active { code = "" } }
    }

    private func submit() {
        guard !submitting else { return }
        editing = false
        message = nil
        submitting = true
        Task {
            defer { submitting = false }
            do {
                let invite: Data?
                if session.inbox.pendingInvite {
                    invite = try await session.pairing.vault.transaction { $0.account?.invite }
                } else {
                    invite = Data(base64Encoded: code.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                guard let invite, invite.count == 32 else {
                    message = "Paste the entire invite code, including the final = sign."
                    return
                }
                code = ""
                _ = try await session.pairing.enroll(invite: invite)
            } catch Relay.Failure.status(let code) where code == 401 || code == 409 {
                message = "That invite expired or was already used. Ask for a new code."
            } catch Relay.Failure.invalidEndpoint {
                message = "This build needs a relay address. Ask your invite provider for a configured build."
            } catch {
                message = "Setup was interrupted. Check your connection and try again."
            }
            await session.refresh()
            session.sync()
        }
    }
}
