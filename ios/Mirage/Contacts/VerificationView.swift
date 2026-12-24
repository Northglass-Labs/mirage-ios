import AVFoundation
import CoreImage.CIFilterBuiltins
import SignalKit
import SwiftUI
import VisionKit

private enum Code {
    static let contact = "mirage-card-v1."
    static let proof = "mirage-verify-v1."

    static func decode(_ text: String, prefix: String) -> Data? {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.utf8.count < 1024, code.hasPrefix(prefix) else { return nil }
        return Data(base64Encoded: String(code.dropFirst(prefix.count)))
    }
}

private struct QR: View {
    let text: String
    var body: some View {
        let generator = CIFilter.qrCodeGenerator()
        let _ = generator.message = Data(text.utf8)
        if let result = generator.outputImage, let image = CIContext().createCGImage(result, from: result.extent) {
            Image(decorative: image, scale: 1)
                .interpolation(.none).resizable().scaledToFit().frame(maxWidth: 215)
                .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 20))
                .frame(maxWidth: .infinity)
        }
    }
}

struct InPersonView: View {
    @Environment(Session.self) private var session
    @State private var name = ""
    @State private var text = ""
    @State private var saving = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Your public card").font(.title2.bold())
                Text("Exchange cards with your friend first. You’ll verify each other next.")
                    .foregroundStyle(Color.muted)
                if let card = session.inbox.card, let data = try? JSONEncoder().encode(card) {
                    let code = Code.contact + data.base64EncodedString()
                    QR(text: code)
                    Button("Copy my card", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                    }.frame(maxWidth: .infinity, minHeight: 44)
                }
                Divider()
                Text("Their public card").font(.title2.bold())
                TextField("Name on this iPhone", text: $name)
                    .textFieldStyle(.roundedBorder).controlSize(.large).autocorrectionDisabled()
                TextField("Paste their card", text: $text)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                ScanButton(title: "Scan their card") { text = $0 }
                Button("Review identity") { save() }.buttonStyle(PrimaryAction())
                    .disabled(text.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
            }.padding(24)
        }
        .background(Color.ink).navigationTitle("Add in person")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save() {
        guard !saving, session.active else { return }
        guard let bytes = Code.decode(text, prefix: Code.contact),
              let card = try? JSONDecoder().decode(Card.self, from: bytes),
              card.id != session.inbox.card?.id else {
            session.alert = "Use your friend’s complete Mirage card. Your own card won’t work."
            return
        }
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(45))
        saving = true
        Task {
            defer { saving = false }
            do {
                try await session.pairing.addFriend(card, name: label)
                await session.refresh()
                guard session.active, session.path.last == .inPerson else { return }
                session.path = [.verify(card.id)]
            } catch {
                await session.refresh()
                session.alert = "Couldn’t add this card. Check it with your friend and try again."
            }
        }
    }
}

struct VerificationView: View {
    @Environment(Session.self) private var session
    let id: UUID
    var group: UUID?
    /// What this phone compared while the screen was open. Kept here, because a check replaces the form.
    @State private var match: Match?
    @State private var finished = false

    struct Match: Equatable {
        let card: Card
        /// They read the digits to each other, so there is no code to scan.
        let digits: Bool
    }

    /// Who has compared. Nil while the person isn't known.
    private struct Checks: Equatable {
        let card: Card
        let mine: Bool
        let theirs: Bool
    }

    private var checks: Checks? {
        if let group {
            return session.details(for: group)?.members.first { $0.id == id }.flatMap { person in
                person.review.map {
                    Checks(card: $0.proof.recipient.card, mine: person.canSend && person.compared, theirs: person.comparedByThem)
                }
            }
        }
        return session.friend(id).map { Checks(card: $0.card, mine: $0.verified, theirs: $0.comparedByThem) }
    }

    /// Only for the identity that was compared.
    private var current: Binding<Match?> {
        Binding { match?.card == checks?.card ? match : nil } set: { match = $0 }
    }

    private var name: String {
        group.flatMap { session.details(for: $0)?.name(id) } ?? session.friend(id)?.name ?? "Your friend"
    }

    var body: some View {
        page
            .overlay {
                if finished {
                    VerifiedMark(name: name, done: close).transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: finished)
            .sensoryFeedback(.success, trigger: match) { $1 != nil }
            .sensoryFeedback(.success, trigger: finished) { $1 }
            // The last of the two checks came in, from either phone. Then nobody needs this code any more.
            .onChange(of: checks) { old, now in
                guard let old, let now, old.card == now.card, now.mine, now.theirs else { return }
                if !(old.mine && old.theirs) { finished = true }
            }
            .onChange(of: match) {
                if current.wrappedValue != nil, let checks, checks.mine, checks.theirs { finished = true }
            }
            .task(id: finished) {
                guard finished else { return }
                AccessibilityNotification.Announcement("Verified. You and \(name) compared codes.").post()
                do { try await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 4 : 1.8)) } catch { return }
                close()
            }
    }

    private func close() {
        let screen = group.map { Screen.groupVerification(group: $0, peer: id) } ?? .verify(id)
        guard finished, session.path.last == screen else { return }
        session.path.removeLast()
    }

    private var page: some View {
        ScrollView {
            if let group {
                if let person = session.details(for: group)?.members.first(where: { $0.id == id }),
                   let review = person.review, let summary = session.inbox.groups.first(where: { $0.id == group }) {
                    VerificationForm(friend: VerificationTarget(card: review.proof.recipient.card, name: person.name,
                        state: person.status, changed: person.changed, waiting: person.waiting, canSend: person.canSend,
                        verified: person.canSend && person.compared, comparedByThem: person.comparedByThem,
                        group: summary.title, review: review), match: current).id(review)
                } else {
                    Text("This check is unavailable. Review the current group members.").padding()
                }
            } else if let friend = session.friend(id) {
                VerificationForm(friend: VerificationTarget(card: friend.card, name: friend.name,
                    state: friend.state, changed: friend.changed, waiting: friend.waiting, canSend: friend.canSend,
                    verified: friend.verified, comparedByThem: friend.comparedByThem,
                    group: nil, review: nil), match: current).id(friend.card)
            }
        }
        .background(Color.ink).navigationTitle(group == nil ? "Details" : "Verify in group")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VerifiedMark: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let name: String
    let done: () -> Void
    @State private var shown = false

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 92)).foregroundStyle(Color.glow)
                .scaleEffect(shown || still ? 1 : 0.5)
                .accessibilityHidden(true)
            Text("Verified").font(.largeTitle.bold())
            Text("You and \(name) compared codes, and they match.")
                .foregroundStyle(Color.muted).multilineTextAlignment(.center)
            Button("Done", action: done).buttonStyle(PrimaryAction()).padding(.top, 10)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.ink.ignoresSafeArea())
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
        .onAppear { withAnimation(.bouncy(duration: 0.45)) { shown = true } }
    }
}

private struct VerificationTarget {
    let card: Card
    let name: String
    let state: String
    let changed: Bool
    let waiting: Bool
    let canSend: Bool
    let verified: Bool
    let comparedByThem: Bool
    let group: String?
    let review: GroupReview?
}

private struct VerificationForm: View {
    @Environment(Session.self) private var session
    let friend: VerificationTarget
    @Binding var match: VerificationView.Match?
    @State private var fingerprint: FingerprintView?
    @State private var comparing = false
    @State private var sending = false
    @State private var resent = false
    @State private var naming = false
    @State private var localName = ""
    @State private var removing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(friend.name).font(.largeTitle.bold())
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { identity }
                VStack(alignment: .leading) { identity }
            }
            if friend.changed {
                Text("This person’s identity changed. Sending and viewing are blocked. Confirm the new card and compare again before trusting it.")
            } else if let match {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Their code matches").font(.headline)
                        Text(match.digits ? "This closes when \(friend.name) confirms the digits too."
                                : "Now let \(friend.name) scan yours. This closes when they have.")
                            .font(.subheadline).foregroundStyle(Color.muted)
                    }
                } icon: {
                    Image(systemName: "checkmark.seal.fill").font(.title).foregroundStyle(Color.glow)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.lagoon.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
                .accessibilityElement(children: .combine)
            } else if friend.comparedByThem && !friend.verified {
                Text("\(friend.name) has checked your code. Now scan theirs, or compare every digit on a trusted call.")
                    .foregroundStyle(Color.muted)
            } else if friend.waiting && !friend.canSend {
                Text("They still need to verify you. You can resend your confirmation if it expired.")
            } else if !friend.verified {
                explanation
            } else {
                Text("Scan each other’s verification code in person or compare every digit on a trusted call.")
                    .foregroundStyle(Color.muted)
            }
            if let fingerprint {
                QR(text: Code.proof + fingerprint.scannable.base64EncodedString())
                if match == nil { ScanButton(title: "Scan verification code") { code in
                    guard let proof = Code.decode(code, prefix: Code.proof) else {
                        session.alert = "Scan the verification code, after exchanging cards."
                        return
                    }
                    submit(friend, proof: .qr(proof))
                } }
                if match == nil {
                    Button("Compare safety number") { comparing = true }
                        .buttonStyle(PrimaryAction())
                }
                if friend.waiting || (friend.review == nil && friend.verified) {
                    Button(resent ? "Confirmation queued" : "Resend verification") {
                        submit(friend, proof: nil)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(resent)
                }
            }
            if friend.review == nil {
                BlockedCopies(peer: friend.card.id)
                Divider()
                Button("Remove friend", systemImage: "person.badge.minus", role: .destructive) { removing = true }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .confirmationDialog("Remove \(friend.name)?", isPresented: $removing, titleVisibility: .visible) {
                        Button("Remove friend", role: .destructive) { session.removeFriend(friend.card) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This deletes your chat and its photos and videos from this iPhone, and stops anything still sending. They aren’t told. Groups you share stay.")
                    }
            }
        }
        .disabled(sending).padding(24)
        .alert("Name on this iPhone", isPresented: $naming) {
            TextField("Local name", text: $localName).autocorrectionDisabled()
            Button("Save") { saveName() }
                .disabled(!(1...45).contains(localName.trimmingCharacters(in: .whitespacesAndNewlines).count))
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only you can see this name. Use up to 45 characters.") }
        .task(id: friend.card.identityKey) {
            do { fingerprint = try await session.pairing.fingerprint(for: friend.card, review: friend.review) }
            catch { session.alert = "Can’t read this identity. Exchange cards again." }
        }
        .sheet(isPresented: $comparing) {
            if let fingerprint {
                SafetyNumber(name: friend.name, inGroup: friend.group != nil, number: fingerprint.number) {
                    comparing = false
                    submit(friend, proof: .number(fingerprint.number))
                } cancel: { comparing = false }
            }
        }
    }

    /// What the check is for and what to do, before any code or number.
    private var explanation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Is this really \(friend.name)?").font(.headline)
            Text("Every phone has its own key for locking messages. This check proves that yours go to \(friend.name)’s phone, with nobody in between who could read or change them.")
                .foregroundStyle(Color.muted)
            Label("**Together:** scan the code on their screen, then let them scan yours.", systemImage: "qrcode.viewfinder")
            Label("**Apart:** call them and compare your safety numbers.", systemImage: "phone")
            Text(friend.group.map { "You do this once with each person in \($0) who isn’t your friend. It counts only in this group." }
                 ?? "You can chat without it.")
                .font(.subheadline).foregroundStyle(Color.muted)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.lagoon.opacity(0.46), in: .rect(cornerRadius: 22))
    }

    @ViewBuilder private var identity: some View {
        Label(friend.state, systemImage: friend.changed ? "exclamationmark.shield" :
                friend.canSend && !friend.verified ? "person.2" : "shield")
            .foregroundStyle(friend.changed ? .orange : Color.glow)
        if friend.group == nil {
            Button("Edit local name", systemImage: "pencil") {
                localName = session.friend(friend.card.id)?.localName ?? ""
                naming = true
            }.frame(minHeight: 44)
        }
    }

    private func saveName() {
        let label = localName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.active, !sending, (1...45).contains(label.count), label.utf8.count <= 4096,
              let owner = session.inbox.card else { return }
        let card = friend.card
        sending = true
        Task {
            defer { sending = false }
            do {
                try await session.pairing.vault.transaction { state in
                    guard try state.enrolled().card == owner, let pin = state.contacts[card.id],
                          pin.isFriend, pin.card == card else { throw Pairing.Failure.identityChanged }
                    if state.friendNames == nil { state.friendNames = [:] }
                    state.friendNames?[card.id] = label
                }
            } catch { session.alert = "Couldn’t save this name. Review the current friend and try again." }
            await session.refresh()
        }
    }

    private func submit(_ friend: VerificationTarget, proof: Proof?) {
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                if let review = friend.review {
                    let group = review.proof.groupID
                    if let proof {
                        try await session.pairing.verify(friend.card, proof: proof, in: group, review: review)
                    } else {
                        try await session.pairing.resend(friend.card, in: group, review: review)
                        resent = true
                    }
                } else if let proof {
                    try await session.pairing.verify(friend.card, proof: proof)
                } else {
                    try await session.pairing.resend(friend.card)
                    resent = true
                }
                await session.refresh()
                session.sync()
                if proof != nil {
                    AccessibilityNotification.Announcement("Their code matches").post()
                    let digits = if case .number = proof { true } else { false }
                    withAnimation { match = .init(card: friend.card, digits: digits) }
                }
            } catch Pairing.Failure.invalidProof {
                session.alert = "Verification codes don’t match. Check your cards together."
            } catch {
                await session.refresh()
                session.alert = "Couldn’t verify. Check your connection and your friend’s current card."
            }
        }
    }
}

/// Says what the number is and what to do with it, because the digits alone mean nothing to people.
struct SafetyNumber: View {
    let name: String
    let inGroup: Bool
    let number: String
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Text("Safety number").font(.title.bold())
                Text("Mirage makes this number from the keys on your two phones. If \(name) sees the same one, nobody is in between.")
                    .foregroundStyle(Color.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 10) {
                    step(1, "Call \(name), so you hear that it’s them.")
                    if inGroup {
                        step(2, "Ask them to open this group’s details, tap **Verify in group** under your name, then **Compare safety number**.")
                    } else {
                        step(2, "Ask them to open your chat, tap your name at the top, then **Compare safety number**.")
                    }
                    step(3, "Read the digits to each other.")
                }
                let digits = Array(number.filter(\.isNumber))
                ForEach(Array(stride(from: 0, to: digits.count, by: 15)), id: \.self) { start in
                    let line = digits.dropFirst(start).prefix(15)
                    Text(stride(from: 0, to: line.count, by: 5).map {
                        String(line.dropFirst($0).prefix(5))
                    }.joined(separator: "  "))
                    .font(.title3.monospaced().bold()).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Button("All digits match", action: confirm).buttonStyle(PrimaryAction())
                Text("If even one digit is different, tap Cancel and don’t send anything private here.")
                    .font(.subheadline).foregroundStyle(Color.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel", role: .cancel, action: cancel).frame(minHeight: 44)
            }.padding(28)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number).").font(.headline).foregroundStyle(Color.glow)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ScanButton: View {
    @Environment(Session.self) private var session
    let title: String
    let receive: (String) -> Void
    @State private var showing = false

    var body: some View {
        Button(title, systemImage: "qrcode.viewfinder") {
            Task {
                #if DEBUG
                if session.camera.synthetic != nil { return }
                #endif
                guard DataScannerViewController.isSupported,
                      await AVCaptureDevice.requestAccess(for: .video),
                      DataScannerViewController.isAvailable else {
                    session.alert = "Camera unavailable. Paste a public card or compare safety numbers instead."
                    return
                }
                showing = true
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .sheet(isPresented: $showing) {
            ZStack(alignment: .topTrailing) {
                Scanner { value in
                    showing = false
                    if let value { receive(value) }
                    else { session.alert = "Couldn’t scan. Use the manual option instead." }
                }
                Button("Close", systemImage: "xmark") { showing = false }
                    .labelStyle(.iconOnly).buttonStyle(CircleControl()).padding()
            }
        }
        .onChange(of: session.active) { if !session.active { showing = false } }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let completion: (String?) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() }
            catch { completion(nil) }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Delegate { Delegate(self) }

    @MainActor final class Delegate: NSObject, DataScannerViewControllerDelegate {
        let owner: Scanner
        init(_ owner: Scanner) { self.owner = owner }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard case .barcode(let code) = addedItems.first, let text = code.payloadStringValue else { return }
            scanner.stopScanning()
            owner.completion(text)
        }
    }
}
