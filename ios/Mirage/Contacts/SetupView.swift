import SwiftUI

struct SetupView: View {
    @Environment(Session.self) private var session
    @State private var submitting = false
    @State private var message: String?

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
                        Text(session.inbox.enrollmentPending ? "Finish setup" : "Welcome to Mirage")
                            .font(.largeTitle.bold()).tracking(-0.9)
                        Text(session.inbox.enrollmentPending
                             ? "Pick up where you left off on this iPhone."
                             : "Share private photos, videos and messages with friends.")
                            .foregroundStyle(Color.muted)
                        if let message {
                            Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        Button(action: submit) {
                            if submitting { ProgressView().tint(.ink).accessibilityLabel("Setting up Mirage") }
                            else {
                                HStack {
                                    Text(session.inbox.enrollmentPending ? "Retry setup" : "Get started")
                                    Image(systemName: "arrow.right").accessibilityHidden(true)
                                }
                            }
                        }
                        .buttonStyle(PrimaryAction()).padding(.top, 14)
                        .disabled(submitting)
                        Label("Keep a passcode on this iPhone to protect your photos.", systemImage: "lock")
                            .font(.footnote).foregroundStyle(Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 14)
                    }
                    .padding(.horizontal, 28).padding(.bottom, 28)
                }
            }
        }
    }

    private func submit() {
        guard !submitting else { return }
        message = nil
        submitting = true
        Task {
            defer { submitting = false }
            do {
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
