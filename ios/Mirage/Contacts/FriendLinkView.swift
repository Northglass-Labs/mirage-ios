import SwiftUI

private struct FriendField: View {
    let title: String
    var prompt: String?
    @Binding var text: String

    var body: some View {
        TextField(title, text: $text, prompt: Text(prompt ?? title).foregroundStyle(Color.muted))
            .autocorrectionDisabled()
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(minHeight: 54)
            .background(.white.opacity(0.07), in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.2)))
    }
}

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
    @State private var label = ""
    @State private var share: SharedLink?
    @State private var busy = false
    @State private var pasting = false
    @State private var pasted = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if pasting {
                    Text("Paste a friend’s link").font(.title2.bold())
                    Text("Review the invitation before sending a request.").foregroundStyle(Color.muted)
                    FriendField(title: "Friend link", text: $pasted)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL).privacySensitive()
                    Button("Review link") {
                        let input = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        pasted = ""
                        pasting = false
                        session.pasteFriendLink(input)
                    }
                    .buttonStyle(PrimaryAction()).disabled(pasted.isEmpty)
                    Button("Cancel", role: .cancel) {
                        pasted = ""
                        pasting = false
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    makeLink
                    VStack(spacing: 0) {
                        option("Paste link", icon: "doc.on.clipboard") { pasting = true }
                        Divider()
                        option("Add in person", icon: "qrcode.viewfinder") { session.path.append(.inPerson) }
                    }
                    .padding(.horizontal, 16)
                    .background(Color.lagoon.opacity(0.46), in: .rect(cornerRadius: 22))
                    if !session.inbox.requests.invites.isEmpty {
                        Text("Active links").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        ForEach(session.inbox.requests.invites) { invite in
                            VStack(alignment: .leading, spacing: 6) {
                                InviteDetails(invite: invite)
                                Button("Cancel link", role: .destructive) { cancel(invite) }
                                    .accessibilityValue(invite.title)
                                    .frame(minHeight: 44)
                            }
                            Divider()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
            .disabled(busy)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.ink.ignoresSafeArea())
        .navigationTitle("Add a friend").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $share) { ShareSheet(link: $0) }
    }

    private var makeLink: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Invite a friend", systemImage: "link").font(.title2.bold()).foregroundStyle(Color.glow)
            Text("Send a link to one friend. They have 24 hours to use it. Then you approve them in Chats.")
                .foregroundStyle(Color.muted)
            VStack(alignment: .leading, spacing: 8) {
                Text("Your friend’s name").font(.headline).accessibilityHidden(true)
                FriendField(title: "Your friend’s name", prompt: "Optional", text: $label)
                    .textInputAutocapitalization(.words)
                    .onChange(of: label) { label = String(label.prefix(45)) }
                Text("They’ll see it and can change it. You’ll see which link is whose.")
                    .font(.subheadline).foregroundStyle(Color.muted)
            }
            Button("Share link", systemImage: "square.and.arrow.up", action: issue)
                .buttonStyle(PrimaryAction()).disabled(!validLabel)
        }
    }

    private var validLabel: Bool {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || FriendLink.canCarry(name)
    }

    private func option(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Color.glow).frame(width: 28)
                Text(title).font(.headline)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(Color.muted)
            }
            .frame(minHeight: 60).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(title)
    }

    private func issue() {
        guard session.active, !busy, share == nil else { return }
        busy = true
        let name = label
        Task {
            defer { busy = false }
            do {
                let url = try await session.pairing.issueLink(now: session.friendTime, label: name)
                await session.refresh()
                guard session.active, session.path.last == .add else { return }
                label = ""
                share = SharedLink(url: url)
            } catch Pairing.Failure.linkLimit {
                session.alert = "You have eight active links. Cancel one or wait for it to expire."
            } catch {
                session.alert = "Couldn’t create a link. Check storage and your HTTPS relay configuration."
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
    var title: String { label.map { "Link for \($0)" } ?? "Link · \(id.uuidString.prefix(6))" }
}

struct InviteDetails: View {
    let invite: FriendInvite

    var body: some View {
        Text(invite.title).font(.headline)
        Text("Created \(Date(timeIntervalSince1970: Double(invite.issuedAt) / 1000).formatted())")
            .font(.subheadline).foregroundStyle(Color.muted)
        Text("Expires \(Date(timeIntervalSince1970: Double(invite.expiresAt) / 1000).formatted())")
            .font(.subheadline).foregroundStyle(Color.muted)
    }
}

struct FriendLinkReview: View {
    @Environment(Session.self) private var session
    @State private var editedName: String?

    var body: some View {
        // Only the edited name carries over. A replacement gets a new
        // submission state and cannot use an old button's action.
        FriendLinkForm(reviewID: session.friendReviewID, name: Binding(
            get: { editedName ?? session.inbox.requests.startingName(for: session.pendingFriendLink) },
            set: { editedName = $0 }
        ))
        .id(session.friendReviewID)
    }
}

private struct FriendLinkForm: View {
    @Environment(Session.self) private var session
    let reviewID: UUID
    @Binding var name: String
    @State private var reviewedReplacement = false
    @State private var recovering = false
    @State private var interrupted = false
    @State private var busy = false
    @State private var submitted = false
    @State private var unavailable = false

    private var validName: Bool {
        FriendLink.isValidName(name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        ScrollView {
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                VStack(alignment: .leading, spacing: 18) {
                    if session.previewingFriendLink {
                        ProgressView("Checking link")
                    } else if session.canRetryPreview {
                        Text("Unlock this iPhone and check available storage to review this link.")
                        Button("Try again", action: session.retryPreview).buttonStyle(PrimaryAction())
                        cancel
                    } else if let link = session.pendingFriendLink, !unavailable,
                              link.expiresAt > Int64(clock.date.timeIntervalSince1970 * 1000),
                              session.friend(link.issuer.id)?.changed != true {
                        review(link)
                    } else {
                        expired
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(24)
            .disabled(busy || !session.active)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.ink.ignoresSafeArea())
        .navigationBarBackButtonHidden()
        .navigationTitle("Friend link").navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func review(_ link: FriendLink) -> some View {
        if session.replacingFriendLink && !reviewedReplacement {
            Text("New friend link").font(.title.bold())
            Text("Account · \(link.issuer.id.uuidString.prefix(6))").font(.headline)
            Text("This link replaced the one you were reviewing. Check the account before sending your name.")
            Button("Review new link") { reviewedReplacement = true }.buttonStyle(PrimaryAction())
            cancel
        } else if session.inbox.requests.awaitingApproval(link) {
            status("Waiting for approval", icon: "clock",
                   message: "You can leave this screen. Look for your friend in Chats after they approve.")
                .onAppear { submitted = true }
        } else if let friend = session.friend(link.issuer.id), friend.card == link.issuer,
                  friend.canSend, !recovering || submitted {
            status(friend.state, icon: "person.2", message: "You can chat with \(friend.name).")
            if friend.connectedByLink && !submitted {
                Text("If your friend didn’t get the confirmation, you can send a new request with this link.")
                    .foregroundStyle(Color.muted)
                Button("Request again") { recovering = true }.frame(minHeight: 44)
            }
        } else if submitted {
            expired
        } else {
            form(link)
        }
    }

    @ViewBuilder private func form(_ link: FriendLink) -> some View {
        Label("Add a friend", systemImage: "person.badge.plus")
            .font(.title.bold()).foregroundStyle(Color.glow)
        Text("Account · \(link.issuer.id.uuidString.prefix(6))").font(.headline)
        Text("The person who shared this link will see your first name and must approve before you can chat.")
            .foregroundStyle(Color.muted)
        FriendField(title: "Your first name", text: $name)
            .textInputAutocapitalization(.words)
        if name == link.name, session.inbox.requests.suggestedName.isEmpty {
            Text("Your friend filled this in. You can change it.").font(.subheadline)
        }
        Text("Use up to 45 characters. This iPhone remembers your name for future requests.")
            .font(.subheadline).foregroundStyle(Color.muted)
        if interrupted {
            Text("Couldn’t send the request. Check your connection and available storage, then try again.")
                .foregroundStyle(Color.blush)
        }
        Button(interrupted ? "Try again" : "Add") { request(link) }
            .buttonStyle(PrimaryAction()).disabled(!validName)
        cancel
    }

    private var cancel: some View {
        Button("Cancel", role: .cancel) { session.path.removeLast() }
            .frame(maxWidth: .infinity, minHeight: 44)
    }

    private var expired: some View {
        status("Link unavailable", icon: "exclamationmark.circle",
               message: "Check that you have your friend’s complete, current link. Ask for a new one if needed.")
    }

    @ViewBuilder private func status(_ title: String, icon: String, message: String) -> some View {
        Label(title, systemImage: icon).font(.title.bold()).foregroundStyle(Color.glow)
        Text(message).foregroundStyle(Color.muted)
        Button("Back to Chats") { session.path = [] }.buttonStyle(PrimaryAction())
    }

    private var currentReview: Bool {
        session.active && session.path.last == .reviewLink && reviewID == session.friendReviewID
            && session.pendingFriendLink != nil
    }

    private func request(_ link: FriendLink) {
        guard currentReview, !busy, !submitted, validName else { return }
        busy = true
        let firstName = name
        Task {
            defer { busy = false }
            guard currentReview else { return }
            do {
                try await session.pairing.request(link, name: firstName)
                await session.refresh()
                submitted = true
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
