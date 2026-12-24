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

    private var connecting: [String] {
        guard case .group(let id) = thread else { return [] }
        return session.inbox.groups.first { $0.id == id }?.connecting ?? []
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
            if let change {
                Button { controls.recipients = true } label: {
                    VStack(spacing: 2) {
                        Label("\(change). Tap to review.", systemImage: "exclamationmark.circle")
                            .font(.footnote.bold()).foregroundStyle(Color.caution)
                        Text("Check who’s in the group and the timer before sending.")
                            .font(.footnote).foregroundStyle(Color.muted)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(group?.details.active != true)
            }
            if !connecting.isEmpty {
                Text("Connecting to \(connecting.formatted(.list(type: .and))). If this takes long, they have to open Mirage.")
                    .font(.footnote).foregroundStyle(Color.muted).multilineTextAlignment(.center)
            }
            if text.utf8.count > 4_096 {
                Text("Message too long. Shorten it to send.")
                    .font(.footnote).foregroundStyle(Color.caution)
            }
            let photos = session.libraryItems(for: thread)
            if !photos.isEmpty { LibraryTrayView(tray: library, items: photos) }
            if let original = session.reply(in: thread) {
                HStack(spacing: 4) {
                    Quote(original: original, name: session.authorName(of: original))
                        .accessibilityLabel("Replying to \(session.authorName(of: original))")
                    Button("Cancel reply", systemImage: "xmark.circle.fill") { session.setReply(nil, in: thread) }
                        .labelStyle(.iconOnly).font(.title3).foregroundStyle(Color.muted)
                        .frame(width: 44, height: 44)
                        .disabled(sending || library.sending)
                }
                .transition(.opacity)
            }
            HStack(alignment: .bottom, spacing: 8) {
                source("Camera", icon: "camera.fill") { session.capture(for: thread) }
                    .disabled(sending || library.sending || !ready)
                source("Photo library", icon: "photo.on.rectangle") { session.openLibrary(for: thread) }
                    .disabled(sending || library.sending || library.isFull || !ready)

                HStack(alignment: .bottom, spacing: 4) {
                    MessageField(text: session.message(for: thread), typing: $controls.typing, paste: pasting)
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty {
                                Text("Message").foregroundStyle(Color.muted.opacity(0.84))
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .disabled(group?.details.active == false || (sending && group != nil) || library.sending)
                        .padding(.leading, 16)
                        .padding(.vertical, 11)
                        .frame(minHeight: 46)
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.headline.bold()).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(canSend ? Color.onGlow : .muted)
                            .frame(width: 36, height: 36)
                            .background(canSend ? Color.glow : .primary.opacity(0.1), in: Circle())
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel(library.hasPhotos ? "Send photos" : "Send message")
                    .disabled(!canSend)
                }
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 23))
                .overlay { RoundedRectangle(cornerRadius: 23).stroke(.primary.opacity(0.11)) }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .sheet(isPresented: $controls.recipients) {
            if let group {
                GroupRecipients(reviewed: session.messageReview(for: group.id) ?? group, approve: session.approveMessage)
            }
        }
    }

    /// Photos from the clipboard wait in the tray, like those from the library.
    private var pasting: (([NSItemProvider]) -> Void)? {
        guard ready, !sending, !library.sending else { return nil }
        return { session.pastePhotos($0, to: thread) }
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
                if let group {
                    await session.sendGroup(.text(text, reply: session.reply(in: thread)?.reference), expected: group.roster)
                }
            }
        }
    }
}
