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
    private var library: LibraryTray { session.library }
    private var blank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Waits for every photo, so none is left behind or arrives out of order.
    private var canSend: Bool {
        guard ready, !sending, !library.sending, !library.isLoading else { return false }
        return library.hasPhotos && blank || ChatPacket.isValidText(text)
    }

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
            let photos = session.libraryItems(for: thread)
            if !photos.isEmpty { LibraryTrayView(tray: library, items: photos) }
            HStack(alignment: .bottom, spacing: 8) {
                source("Camera", icon: "camera.fill") { session.capture(for: thread) }
                    .disabled(sending || library.sending || !ready)
                source("Photo library", icon: "photo.on.rectangle") { session.openLibrary(for: thread) }
                    .disabled(sending || library.sending || library.isFull || !ready)

                HStack(alignment: .bottom, spacing: 4) {
                    TextField("Message", text: session.message(for: thread),
                              prompt: Text("Message").foregroundStyle(Color.muted.opacity(0.84)), axis: .vertical)
                        .lineLimit(1...5)
                        .disabled(group?.details.active == false || (sending && group != nil) || library.sending)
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
                    .accessibilityLabel(library.hasPhotos ? "Send photos" : "Send message")
                    .disabled(!canSend)
                }
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 23))
                .overlay { RoundedRectangle(cornerRadius: 23).stroke(.white.opacity(0.11)) }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func source(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: 46, height: 46)
                .background(Color.lagoon, in: Circle())
        }
        .accessibilityLabel(title)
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
            if library.hasPhotos {
                await session.sendLibrary(library, then: blank ? "" : text, to: thread, policy: policy, audience: group?.roster)
                return
            }
            switch thread {
            case .direct(let peer):
                await session.sendMessage(to: peer, expectedPolicy: policy)
            case .group:
                if let group { await session.sendGroup(.text(text), expected: group.roster) }
            }
        }
    }
}
