import SwiftUI

struct SetupView: View {
    @Environment(Session.self) private var session
    @State private var submitting = false
    /// What the button was pressed for. The vault has a pending account as soon as setup begins.
    @State private var resumed = false
    @State private var message: String?
    @State private var name = ""
    private var resumes: Bool { submitting ? resumed : session.inbox.enrollmentPending }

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
                        Text(resumes ? "Finish Setup" : "Welcome to Mirage")
                            .font(.largeTitle.bold()).tracking(-0.9)
                        Text(resumes
                             ? "Pick up where you left off on this iPhone."
                             : "Share private photos, videos and messages with friends.")
                            .foregroundStyle(Color.muted)
                        if !resumes {
                            UsernameField(text: $name)
                                .padding(.horizontal, 14).frame(minHeight: 54)
                                .background(.white.opacity(0.07), in: .rect(cornerRadius: 16))
                                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.2)))
                                .padding(.top, 6)
                            Text("Friends and people in your groups see it.")
                                .font(.subheadline).foregroundStyle(Color.muted)
                        }
                        if let message {
                            Text(message).font(.callout).foregroundStyle(Color.caution).fixedSize(horizontal: false, vertical: true)
                        }
                        Button(action: submit) {
                            if submitting { ProgressView().accessibilityLabel("Setting up Mirage") }
                            else {
                                HStack {
                                    Text(resumes ? "Retry Setup" : "Get Started")
                                    Image(systemName: "arrow.right").accessibilityHidden(true)
                                }
                            }
                        }
                        .buttonStyle(PrimaryAction()).padding(.top, 14)
                        .disabled(!resumes && !UsernameField.isValid(name))
                        .disabled(submitting)
                    }
                    .padding(.horizontal, 28).padding(.bottom, 28)
                }
            }
        }
    }

    private func submit() {
        guard !submitting else { return }
        message = nil
        resumed = session.inbox.enrollmentPending
        submitting = true
        session.work {
            defer { submitting = false }
            do {
                // Setup that an earlier build began asks for it afterwards.
                if !resumes { try await session.pairing.setUsername(name) }
                _ = try await session.pairing.enroll()
            } catch Relay.Failure.status(429) {
                message = "Mirage has reached its hourly limit for new accounts. Try again in an hour."
            } catch Relay.Failure.status(409) {
                message = "That account ID is taken. Try again to create a new one."
            } catch Relay.Failure.status(401) {
                message = "Access for this device has been revoked. Contact your relay operator."
            } catch Relay.Failure.invalidEndpoint {
                message = "This build needs a relay address. Install a configured build to continue."
            } catch {
                message = "Setup was interrupted. Check your connection and try again."
            }
            await session.refresh()
            session.sync()
        }
    }
}
