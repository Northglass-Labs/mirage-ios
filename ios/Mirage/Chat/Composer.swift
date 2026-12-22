import SwiftUI

struct Composer: View {
    @Environment(Session.self) private var session
    @Environment(ThreadControls.self) private var controls
    let thread: ConversationID
    let policy: ChatPolicy
    @State private var sending = false

    private var text: String { session.message(for: thread).wrappedValue }
    private var group: GroupDestination? {
        guard case .group(let id) = thread else { return nil }
        return session.destination(for: id)
    }

    private var change: String? {
        guard let group, let reviewed = session.messageReview(for: group.id) else { return nil }
        return group.change(since: reviewed)
    }

    private var ready: Bool {
        if case .group = thread { return group?.canSend == true && change == nil }
        return true
    }
    private var canSend: Bool { ready && !sending && ChatPacket.isValidText(text) }

    var body: some View {
        @Bindable var controls = controls
        VStack(spacing: 6) {
            if let group {
                if let change {
                    Label(change, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        .font(.footnote.bold())
                    Text("Check recipients and the timer before sending.").font(.footnote).foregroundStyle(Color.muted)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { options(group, inline: true) }
                    VStack(spacing: 0) { options(group, inline: false) }
                }
                .sheet(isPresented: $controls.recipients) {
                    GroupRecipients(reviewed: session.messageReview(for: group.id) ?? group,
                                    approve: session.approveMessage)
                }
            }
            if text.utf8.count > 4_096 {
                Text("Message too long. Shorten it to send.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    session.capture(for: thread)
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.title3).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(width: 46, height: 46)
                        .background(Color.lagoon, in: Circle())
                }
                .accessibilityLabel("Camera")
                .disabled(sending || !ready)

                HStack(alignment: .bottom, spacing: 4) {
                    TextField("Message", text: session.message(for: thread),
                              prompt: Text("Message").foregroundStyle(Color.muted.opacity(0.84)), axis: .vertical)
                        .lineLimit(1...5)
                        .disabled(group?.details.active == false || (sending && group != nil))
                        .padding(.leading, 16)
                        .padding(.vertical, 11)
                        .frame(minHeight: 46)
                        .accessibilityLabel("Message")
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.headline.bold()).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(canSend ? Color.ink : Color.muted)
                            .frame(width: 36, height: 36)
                            .background(canSend ? Color.glow : .white.opacity(0.1), in: Circle())
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Send message")
                    .disabled(!canSend)
                }
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 23))
                .overlay { RoundedRectangle(cornerRadius: 23).stroke(.white.opacity(0.11)) }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    @ViewBuilder private func options(_ group: GroupDestination, inline: Bool) -> some View {
        RecipientCount(target: group) { controls.recipients = true }
            .disabled(!group.details.active)
        if inline { Spacer(minLength: 4) }
        Button {
            controls.timer = true
        } label: {
            Label(group.timerLabel, systemImage: "timer")
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }
        .accessibilityLabel("Chat timer").accessibilityValue(group.timerLabel)
        .disabled(group.timerAudience == nil)
    }

    private func send() {
        guard canSend, session.isViewing(thread) else { return }
        sending = true
        Task { [text, group] in
            defer { sending = false }
            switch thread {
            case .direct(let peer):
                await session.sendMessage(to: peer, expectedPolicy: policy)
            case .group:
                if let group { await session.sendGroup(.text(text), expected: group.roster) }
            }
        }
    }
}
