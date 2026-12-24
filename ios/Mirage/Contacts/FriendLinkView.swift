import SwiftUI

private struct SharedLink: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ShareSheet: UIViewControllerRepresentable {
    let link: SharedLink

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [link.url.absoluteString], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct FriendLinkView: View {
    @Environment(Session.self) private var session
    @State private var note = ""
    @State private var share: SharedLink?
    @State private var busy = false

    var body: some View {
        List {
            Section {
                TextField("Note", text: $note, prompt: Text("Note (optional)"))
                    .autocorrectionDisabled().textInputAutocapitalization(.sentences)
                    .onChange(of: note) { note = String(note.prefix(45)) }
            } header: { Text("Invite a Friend") } footer: {
                Text("Send this link to one friend. It works once, for 24 hours. They’ll see your username, and you approve their request. Only you see the note, to remember who a link is for.")
                    .foregroundStyle(Color.muted)
            }
            Section {
                Button("Share Link", systemImage: "square.and.arrow.up", action: issue)
                    .buttonStyle(PrimaryAction()).disabled(!validNote)
            }
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            Section {
                LabeledContent("Got a Link?") { PasteText { session.pasteFriendLink($0) } }
                NavigationLink(value: Screen.inPerson) { Label("Add in Person", systemImage: "qrcode.viewfinder") }
            }
            if !session.inbox.requests.invites.isEmpty {
                Section("Active Links") {
                    ForEach(session.inbox.requests.invites) { invite in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(invite.title)
                                Text(invite.expiry).font(.subheadline).foregroundStyle(Color.muted)
                            }
                            Spacer(minLength: 8)
                            Button("Cancel", role: .destructive) { cancel(invite) }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Cancel link").accessibilityValue(invite.title)
                        }
                        .swipeActions { Button("Cancel Link", role: .destructive) { cancel(invite) } }
                    }
                }
            }
        }
        .listPage()
        .disabled(busy)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Add Friend").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $share) { ShareSheet(link: $0) }
    }

    private var validNote: Bool {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || FriendLink.isValidName(text)
    }

    private func issue() {
        guard session.active, !busy, share == nil else { return }
        busy = true
        let text = note
        Task {
            defer { busy = false }
            do {
                let url = try await session.pairing.issueLink(now: session.friendTime, note: text)
                await session.refresh()
                guard session.active, session.path.last == .add else { return }
                note = ""
                share = SharedLink(url: url)
            } catch Pairing.Failure.linkLimit {
                session.alert = "You have eight active links. Cancel one or wait for it to expire."
            } catch {
                session.alert = "Couldn’t create a link. Check your connection and storage, then try again."
            }
        }
    }

    private func cancel(_ invite: FriendInvite) {
        guard session.active, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await session.pairing.cancelLink(id: invite.id, now: session.friendTime) }
            catch { session.alert = "Couldn’t cancel this link. Check storage and try again." }
            await session.refresh()
        }
    }
}

extension FriendInvite {
    private static func text(_ time: Int64) -> String {
        Date(timeIntervalSince1970: Double(time) / 1000).formatted(.dateTime.weekday(.wide).hour().minute())
    }
    var issued: String { Self.text(issuedAt) }
    var title: String { label ?? "Link from \(issued)" }
    var expiry: String { "Expires \(Self.text(expiresAt))" }
}

struct FriendLinkReview: View {
    @Environment(Session.self) private var session

    var body: some View {
        // A replacement gets a new submission state and cannot use an old button's action.
        FriendLinkForm(reviewID: session.friendReviewID).id(session.friendReviewID)
    }
}

private struct FriendLinkForm: View {
    @Environment(Session.self) private var session
    let reviewID: UUID
    @State private var reviewedReplacement = false
    @State private var recovering = false
    @State private var interrupted = false
    @State private var busy = false
    @State private var submitted = false
    @State private var unavailable = false

    var body: some View {
        ScrollView {
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                VStack(spacing: 18) {
                    if session.previewingFriendLink {
                        ProgressView("Checking link")
                    } else if session.canRetryPreview {
                        Text("Unlock this iPhone and check available storage to review this link.")
                        Button("Try Again", action: session.retryPreview).buttonStyle(PrimaryAction())
                        cancel
                    } else if let link = session.pendingFriendLink, !unavailable,
                              link.expiresAt > Int64(clock.date.timeIntervalSince1970 * 1000),
                              session.friend(link.issuer.id)?.changed != true {
                        review(link)
                    } else {
                        status("Link Unavailable", icon: "exclamationmark.circle",
                               message: "Check that you have your friend’s complete, current link. Ask for a new one if needed.")
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            }
            .padding(24)
            .disabled(busy || !session.active)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .background(Color.ink.ignoresSafeArea())
        .overlay {
            if submitted {
                DoneMark(title: "Request Sent", message: "You can write to each other once they approve it.",
                         icon: "checkmark.circle.fill", close: session.closeFriendLink)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: submitted)
        .navigationBarBackButtonHidden()
        .navigationTitle("Friend Link").navigationBarTitleDisplayMode(.inline)
    }

    /// The link's own claim, unless this phone knows them.
    private func name(of link: FriendLink) -> String {
        session.friend(link.issuer.id)?.name ?? session.inbox.requests.names[link.issuer.id]
            ?? link.username ?? "Account · \(link.issuer.id.uuidString.prefix(6))"
    }

    @ViewBuilder private func review(_ link: FriendLink) -> some View {
        if session.replacingFriendLink && !reviewedReplacement {
            Text("New Friend Link").font(.title.bold())
            Text("You opened another link while you were reviewing one. This one is from \(name(of: link)).")
                .foregroundStyle(Color.muted)
            Button("Review New Link") { reviewedReplacement = true }.buttonStyle(PrimaryAction())
            cancel
        } else if session.inbox.requests.awaitingApproval(link) {
            status("Request Sent", icon: "checkmark.circle",
                   message: "\(name(of: link)) has to approve it. You can write to each other then.")
        } else if let friend = session.friend(link.issuer.id), friend.card == link.issuer,
                  friend.canSend, !recovering {
            status("You’re Connected", icon: "person.2", message: "You can chat with \(friend.name).")
            if friend.connectedByLink {
                Button("Request Again") { recovering = true }
                    .frame(minHeight: 44)
                    .accessibilityHint("Use this if your messages don’t reach them")
            }
        } else {
            form(link)
        }
    }

    @ViewBuilder private func form(_ link: FriendLink) -> some View {
        let name = name(of: link)
        Initials(name: name, diameter: 88)
        Text(name).font(.title.bold())
        Text("sent you a friend link. They’ll see your username, **\(session.inbox.username ?? "")**, and approve your request.")
            .foregroundStyle(Color.muted)
        if interrupted {
            Text("Couldn’t send the request. Check your connection and available storage, then try again.")
                .foregroundStyle(Color.caution)
        }
        Button { request(link) } label: {
            if busy { ProgressView().accessibilityLabel("Sending") }
            else { Text(interrupted ? "Try Again" : "Add Friend") }
        }
        .buttonStyle(PrimaryAction())
        cancel
    }

    private var cancel: some View {
        Button("Cancel", role: .cancel, action: session.closeFriendLink)
            .frame(maxWidth: .infinity, minHeight: 44)
    }

    @ViewBuilder private func status(_ title: String, icon: String, message: String) -> some View {
        Image(systemName: icon).font(.system(size: 56)).foregroundStyle(Color.glow).accessibilityHidden(true)
        Text(title).font(.title.bold())
        Text(message).foregroundStyle(Color.muted)
        Button("Done", action: session.closeFriendLink).buttonStyle(PrimaryAction())
    }

    private var currentReview: Bool {
        session.active && session.path.last == .reviewLink && reviewID == session.friendReviewID
            && session.pendingFriendLink != nil
    }

    private func request(_ link: FriendLink) {
        guard currentReview, !busy, !submitted else { return }
        busy = true
        Task {
            defer { busy = false }
            guard currentReview else { return }
            do {
                try await session.pairing.request(link)
                submitted = true
                await session.refresh()
                session.sync()
            } catch {
                switch error {
                case is Pairing.Failure, Relay.Failure.invalidEndpoint, Relay.Failure.invalidResponse:
                    unavailable = true
                default:
                    interrupted = true
                }
                await session.refresh()
            }
        }
    }
}
