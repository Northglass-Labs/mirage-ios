import SwiftUI

/// A friend's page, or that of someone in a group.
struct ProfileView: View {
    @Environment(Session.self) private var session
    let id: UUID
    var group: UUID?
    @State private var comparing = false
    /// The last known state of the comparison. Mirage forgets a group's details while it isn't active, and an open
    /// sheet has to outlast that.
    @State private var known: SafetyNumberTarget?
    @State private var choosingTimer = false
    @State private var naming = false
    @State private var nickname = ""
    @State private var removing = false
    @State private var leaving = false
    @State private var busy = false
    /// They leave the group before this page is gone.
    @State private var removed: GroupDetails.Person?

    private var friend: Friend? { session.friend(id) }
    private var details: GroupDetails? { group.flatMap { session.destination(for: $0)?.details } }
    private var member: GroupDetails.Person? { details?.members.first { $0.id == id } ?? removed }

    private var live: SafetyNumberTarget? { .live(friend, member) }
    private var target: SafetyNumberTarget? { .offered(friend, member) }

    var body: some View {
        Group {
            if let name = friend?.name ?? member?.name {
                List { sections(name) }
                    .scrollContentBackground(.hidden)
                    .disabled(busy)
            } else {
                ContentUnavailableView("Not Available", systemImage: "person.slash",
                                       description: Text("They’re no longer in this group."))
            }
        }
        .background(Color.paper.ignoresSafeArea())
        .navigationTitle("Details").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            session.sync()
            #if DEBUG
            if SyntheticScenario.opened == "number" { compare() }
            if SyntheticScenario.opened == "timer" { choosingTimer = true }
            #endif
        }
        .sheet(isPresented: $comparing) {
            if let target = live ?? known { SafetyNumberView(target: target) }
        }
        .onChange(of: live, initial: true) { _, now in
            if let now { known = now }
        }
        .sheet(isPresented: $choosingTimer) { ChatTimer(thread: .direct(id)) }
        .tint(.glow)
        .alert("Nickname", isPresented: $naming) {
            TextField("Nickname", text: $nickname).autocorrectionDisabled()
            Button("Save", action: saveNickname)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only you see it. Leave it empty to use their username.") }
        .systemButtons()
    }

    @ViewBuilder private func sections(_ name: String) -> some View {
        // Until the group's details are there, it may have another key for them than the one that was compared.
        let verified = target?.verified == true && (group == nil || details != nil)
        Section {
            VStack(spacing: 12) {
                Initials(name: name, diameter: 92)
                HStack(spacing: 6) {
                    Text(name).font(.title.bold()).multilineTextAlignment(.center)
                    if verified {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.glow)
                            .accessibilityLabel("Verified")
                    }
                }
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            }
            .frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)

        status(name)

        Section {
            if let username = friend?.username ?? member?.username {
                LabeledContent("Username", value: username)
            }
            ValueRow(title: "Nickname", value: friend?.localName ?? member?.localName ?? "None") {
                nickname = friend?.localName ?? member?.localName ?? ""
                naming = true
            }
        }

        Section {
            if let friend, friend.canSend {
                ValueRow(title: "Chat Timer", value: friend.policy.duration.label) { choosingTimer = true }
            }
            if target != nil {
                ValueRow(title: "Verify Safety Number", value: verified ? "Verified" : "", action: compare)
            }
        }

        let shared = session.inbox.groups(with: id)
        if !shared.isEmpty {
            Section("Groups You Share") {
                ForEach(shared) { group in
                    HStack(spacing: 12) {
                        GroupIcon(emoji: group.emoji, diameter: 34)
                        Text(group.title)
                    }
                }
            }
        }

        if friend == nil, let member { invitation(member) }

        Section {
            if let details, let member, details.active, details.creator?.isMe == true {
                Button("Remove from Group", role: .destructive) { leaving = true }
                    .disabled(details.pending != nil)
                    .tint(.glow)
                    .confirmationDialog("Remove \(member.name) from this group?", isPresented: $leaving, titleVisibility: .visible) {
                        Button("Remove from Group", role: .destructive) { remove(from: details) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Once confirmed, they won’t get new messages. Earlier deliveries can still arrive.")
                    }
                    .systemButtons()
            }
            if let friend {
                Button("Remove Friend", role: .destructive) { removing = true }
                    .tint(.glow)
                    .confirmationDialog("Remove \(friend.name)?", isPresented: $removing, titleVisibility: .visible) {
                        Button("Remove Friend", role: .destructive) { session.removeFriend(friend.card) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This deletes your chat and its photos and videos from this iPhone, and stops anything still sending. They aren’t told. Groups you share stay.")
                    }
                    .systemButtons()
            }
        }

        if friend != nil, !session.inbox.blockedCopies(for: .direct(id)).isEmpty {
            Section { BlockedCopies(peer: id) }
        }
    }

    /// What keeps the two from writing to each other, with the way out.
    @ViewBuilder private func status(_ name: String) -> some View {
        if let details, let member, member.differentKey {
            Section {
                Label("Different key in this group", systemImage: "exclamationmark.shield").foregroundStyle(Color.caution)
                Text(details.differentKeyNote(for: member, name: name))
            }
        } else if friend?.changed ?? member?.changed ?? false {
            Section {
                Label("Safety number changed", systemImage: "exclamationmark.shield").foregroundStyle(Color.caution)
                Text("The key of \(name)’s phone isn’t the one you know. Nothing is sent or shown until you compare numbers. If theirs is different, add them again in person.")
                if target != nil { Button("Verify Safety Number", action: compare) }
                Button("Add in Person") { session.path.append(.inPerson) }
            }
        } else if let friend, !friend.canSend {
            Section {
                if friend.waiting {
                    Text("\(name) still has to verify you. Then you can chat.")
                } else if friend.unconfirmed {
                    Text("\(name)’s iPhone never confirmed that you’re friends. Send a new link to try again.")
                    Button("Invite Again") { session.path.append(.add) }
                } else {
                    Text(friend.comparedByThem ? "\(name) has scanned your code. Scan theirs to start chatting."
                                               : "Scan each other’s code to start chatting.")
                    Button("Verify Safety Number", action: compare)
                }
            }
        }
    }

    @ViewBuilder private func invitation(_ member: GroupDetails.Person) -> some View {
        let requests = session.inbox.requests
        if requests.asked[id] != nil {
            Section {
                Label("Request Sent", systemImage: "checkmark").foregroundStyle(Color.muted)
            } footer: { Text("\(member.name) has to approve it.").foregroundStyle(Color.muted) }
        } else if !member.changed, group != nil {
            let review = requests.incoming.first { $0.peer == id }
            Section {
                Button(review == nil ? "Add Friend" : "Accept Friend Request", action: offer)
                    .disabled(review == nil && !member.takesOffers)
            } footer: {
                Group {
                    if review != nil {
                        Text("\(member.name) asked to be your friend.")
                    } else if member.takesOffers {
                        Text("Friends can write to each other outside this group.")
                    } else {
                        Text("\(member.name) needs the newest version of Mirage before you can add them here.")
                    }
                }
                .foregroundStyle(Color.muted)
            }
        }
    }

    private func compare() {
        if target != nil { comparing = true }
    }

    private func offer() {
        guard let group, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            await session.offerFriendship(to: id, in: group)
        }
    }

    private func saveNickname() {
        guard let card = friend?.card ?? details?.roster.member(id)?.card, session.active, !busy else { return }
        busy = true
        Task { [nickname] in
            defer { busy = false }
            do { try await session.pairing.vault.transaction { try $0.setNickname(nickname, for: card) } }
            catch { session.alert = "Couldn’t save this nickname. Use up to 45 characters." }
        }
    }

    private func remove(from details: GroupDetails) {
        guard session.active, !busy else { return }
        busy = true
        removed = member
        session.work {
            defer { busy = false }
            var failed = false
            do { try await session.groups.remove(id, from: details.roster) }
            // One that waits for the relay shows on the group's page.
            catch { failed = await !session.awaitsChange(of: details.id) }
            await session.refresh()
            guard session.path.last == .member(group: details.id, peer: id) else { return }
            if failed {
                removed = nil
                session.alert = "Couldn’t confirm this change. Review the current members and try again."
            } else {
                session.path.removeLast()
            }
        }
    }
}
