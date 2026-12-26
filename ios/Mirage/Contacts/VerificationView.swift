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
                .interpolation(.none).resizable().scaledToFit()
        }
    }
}

/// What someone shows when they add a friend in person. Builds before 10 have no name in it.
private struct PublicCard: Codable {
    let id: UUID
    let identityKey: Data
    let name: String?
}

struct InPersonView: View {
    @Environment(Session.self) private var session
    @State private var saving = false

    var body: some View {
        List {
            Section {
                if let card = session.inbox.card, let data = try? JSONEncoder().encode(
                    PublicCard(id: card.id, identityKey: card.identityKey, name: session.inbox.username)) {
                    let code = Code.contact + data.base64EncodedString()
                    QR(text: code).frame(maxWidth: 215)
                        .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 20))
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .accessibilityElement().accessibilityLabel("Your card’s code").accessibilityAddTraits(.isImage)
                    Button("Copy My Card", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                    }
                }
            } header: { Text("Your Card") } footer: {
                Text("Exchange cards with your friend first. You’ll verify each other next.").foregroundStyle(Color.muted)
            }
            Section("Their Card") {
                ScanButton(receive: save) { session.alert = $0 } label: {
                    Label("Scan Their Card", systemImage: "qrcode.viewfinder").foregroundStyle(Color.glow)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                LabeledContent("Copied Their Card?") { PasteText(receive: save) }
            }
            .disabled(saving)
        }
        .listPage()
        .navigationTitle("Add in Person").navigationBarTitleDisplayMode(.inline)
    }

    private func save(_ text: String) {
        guard !saving, session.active else { return }
        guard let bytes = Code.decode(text, prefix: Code.contact),
              let shown = try? JSONDecoder().decode(PublicCard.self, from: bytes),
              shown.id != session.inbox.card?.id else {
            session.alert = "Use your friend’s complete Mirage card. Your own card won’t work."
            return
        }
        let card = Card(id: shown.id, identityKey: shown.identityKey)
        saving = true
        Task {
            defer { saving = false }
            do {
                try await session.pairing.addFriend(card, name: shown.name)
                await session.refresh()
                guard session.active, session.path.last == .inPerson else { return }
                session.path = [.profile(card.id)]
            } catch Pairing.Failure.identityChanged {
                session.alert = "This card doesn’t match the one you have for this person. Nothing was changed."
            } catch {
                await session.refresh()
                session.alert = "Couldn’t add this card. Check it with your friend and try again."
            }
        }
    }
}

/// Whose number this is, and who has compared it so far.
struct SafetyNumberTarget: Equatable {
    let card: Card
    let name: String
    let verified: Bool
    let verifiedByThem: Bool
    /// The membership, for someone who isn't a friend.
    let review: GroupReview?
    /// Their phone may still wait for this phone's check.
    let canRepeat: Bool
}

extension SafetyNumberTarget {
    /// How a comparison with them stands. One check counts everywhere: a friend's goes to them directly, anyone
    /// else's through the group.
    static func live(_ friend: Friend?, _ member: GroupDetails.Person?) -> Self? {
        if let friend {
            return Self(card: friend.card, name: friend.name, verified: friend.verified || friend.waiting,
                        verifiedByThem: friend.comparedByThem, review: nil, canRepeat: friend.waiting)
        }
        guard let member, let review = member.review else { return nil }
        return Self(card: review.proof.recipient.card, name: member.name,
                    verified: member.canSend && member.compared, verifiedByThem: member.comparedByThem,
                    review: review, canRepeat: member.waiting && !member.comparedByThem)
    }

    /// What their page offers to compare: nothing for a key that only this group has. A comparison that is open
    /// goes on, because a changed number can turn into such a key by matching.
    static func offered(_ friend: Friend?, _ member: GroupDetails.Person?) -> Self? {
        member?.differentKey == true ? nil : live(friend, member)
    }
}

struct SafetyNumberView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let target: SafetyNumberTarget
    @State private var fingerprint: FingerprintView?
    /// The card whose code this phone scanned while the sheet was open.
    @State private var scanned: Card?
    @State private var busy = false
    @State private var repeated = false
    @State private var finished = false
    @State private var problem: String?

    @Environment(\.dynamicTypeSize) private var textSize

    private struct Checks: Equatable {
        let card: Card
        let mine: Bool
        let theirs: Bool
    }

    private var checks: Checks {
        Checks(card: target.card, mine: target.verified, theirs: target.verifiedByThem)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    if let fingerprint { card(fingerprint) } else { ProgressView().frame(minHeight: 420) }
                    if scanned == target.card, !target.verifiedByThem {
                        Label("Their code matches. Now let \(target.name) scan yours.", systemImage: "checkmark.circle.fill")
                            .font(.headline).foregroundStyle(Color.glow)
                    }
                    if target.verified {
                        Label("Verified", systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(Color.glow)
                            .frame(minHeight: 44)
                    } else if let fingerprint {
                        Button("Mark as Verified") { submit(.number(fingerprint.number)) }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
                    }
                    if target.canRepeat {
                        Button(repeated ? "Sent Again" : "Send My Check Again") { submit(nil) }
                            .frame(minHeight: 44).disabled(repeated)
                    }
                    VStack(spacing: 6) {
                        Text("If \(target.name)’s phone shows the same number, your messages go only to them. Compare it in person or on a call, or scan their code.")
                            .foregroundStyle(Color.muted).multilineTextAlignment(.center)
                        NavigationLink("Learn More") { SafetyNumberHelp(name: target.name) }
                            .frame(minHeight: 44)
                    }
                    .font(.subheadline)
                }
                .padding(22)
            }
            .disabled(busy)
            .background(Color.ink.ignoresSafeArea())
            .navigationTitle("Verify Safety Number").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() } } }
        }
        .overlay {
            if finished {
                DoneMark(title: "Verified", message: "You and \(target.name) compared codes, and they match.",
                         icon: "checkmark.seal.fill") { dismiss() }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: finished)
        .sensoryFeedback(.success, trigger: scanned) { $1 != nil }
        // The last of the two checks came in, from either phone. Then nobody needs this code any more.
        .onChange(of: checks) { old, now in
            guard old.card == now.card, now.mine, now.theirs, !(old.mine && old.theirs) else { return }
            finished = true
        }
        .task(id: target.card.identityKey) {
            do { fingerprint = try await session.pairing.fingerprint(for: target.card, review: target.review) }
            catch { problem = "Can’t read this safety number. Close this and try again." }
        }
        .tint(.glow)
        .alert($problem)
    }

    private func card(_ fingerprint: FingerprintView) -> some View {
        let rows = SafetyNumber.rows(fingerprint.number, columns: textSize.isAccessibilitySize ? 2 : 4)
        return VStack(spacing: 18) {
            HStack {
                Spacer()
                ShareLink(item: SafetyNumber.message(fingerprint.number)) {
                    Image(systemName: "square.and.arrow.up").font(.title3.weight(.medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Share safety number")
            }
            .padding(.bottom, -14)
            ScanButton { code in
                guard let proof = Code.decode(code, prefix: Code.proof) else {
                    problem = "This isn’t a safety number. Scan the code on this same page on their phone."
                    return
                }
                submit(.qr(proof))
            } fail: { problem = $0 } label: {
                VStack(spacing: 10) {
                    QR(text: Code.proof + fingerprint.scannable.base64EncodedString()).frame(maxWidth: 190)
                    Text("Tap to Scan").font(.footnote.weight(.medium)).foregroundStyle(Color(white: 0.4))
                }
                .padding(18).background(.white, in: .rect(cornerRadius: 22))
            }
            .accessibilityLabel("Tap to scan their code")
            VStack(spacing: 8) {
                ForEach(rows, id: \.self) { row in
                    Text(row.joined(separator: "  ")).lineLimit(1).minimumScaleFactor(0.5)
                        .accessibilityLabel(row.map { $0.map(String.init).joined(separator: " ") }.joined(separator: ", "))
                }
            }
            .font(.title3.monospaced().weight(.medium))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 26)
        .frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [.violet.mix(with: .black, by: 0.14), .violet.mix(with: .black, by: 0.5)], startPoint: .top, endPoint: .bottom),
                    in: .rect(cornerRadius: 30))
    }

    /// Nil only sends this phone's earlier check again.
    private func submit(_ proof: Proof?) {
        guard !busy else { return }
        busy = true
        session.work { [target] in
            defer { busy = false }
            do {
                switch (target.review, proof) {
                case (let review?, let proof?):
                    try await session.pairing.verify(target.card, proof: proof, in: review.proof.groupID, review: review)
                case (let review?, nil):
                    try await session.pairing.resend(target.card, in: review.proof.groupID, review: review)
                case (nil, let proof?): try await session.pairing.verify(target.card, proof: proof)
                case (nil, nil): try await session.pairing.resend(target.card)
                }
                await session.refresh()
                session.sync()
                switch proof {
                case .qr:
                    withAnimation { scanned = target.card }
                    // Scanning again once both have checked still deserves an answer.
                    if target.verified, target.verifiedByThem { finished = true }
                case .number: break
                case nil: repeated = true
                }
            } catch Pairing.Failure.invalidProof {
                problem = "This code doesn’t match. Make sure you scan \(target.name)’s phone. If it still doesn’t, don’t send anything private here."
            } catch {
                await session.refresh()
                problem = "Couldn’t verify. Check your connection and try again."
            }
        }
    }
}

enum SafetyNumber {
    /// 12 groups of 5 digits, in 3 rows unless the text is very large.
    static func rows(_ number: String, columns: Int = 4) -> [[String]] {
        let digits = Array(number.filter(\.isNumber))
        let groups = stride(from: 0, to: digits.count, by: 5).map { String(digits[$0..<min($0 + 5, digits.count)]) }
        return stride(from: 0, to: groups.count, by: columns).map { Array(groups[$0..<min($0 + columns, groups.count)]) }
    }

    static func message(_ number: String) -> String {
        (["Our Mirage Safety Number:"] + rows(number).map { $0.joined(separator: " ") }).joined(separator: "\n")
    }
}

private struct SafetyNumberHelp: View {
    let name: String

    var body: some View {
        List {
            Section("What It Is") {
                Text("Every phone has its own key for locking messages. Mirage makes this number from your key and \(name)’s, so both phones show the same one.")
                Text("If they match, nobody is in between who could read or change what you send.")
            }
            Section("How to Compare") {
                Label("**Together:** tap the code and scan the one on their screen. Then let them scan yours.", systemImage: "qrcode.viewfinder")
                Label("**Apart:** call them and read the digits to each other, or share the number in another app you trust.", systemImage: "phone")
                Text("\(name) finds it on your page: they tap your name at the top of the chat, then **Verify Safety Number**.")
            }
            Section("Good to Know") {
                Text("You can chat without it. Once verified, it counts in every group you share.")
                Text("Someone who gets a new iPhone or installs Mirage again is a new person here, with a new number. Add them again and compare once more.")
                Text("If even one digit is different, don’t send anything private.")
            }
        }
        .listPage()
        .navigationTitle("Safety Numbers").navigationBarTitleDisplayMode(.inline)
    }
}

private struct ScanButton<Title: View>: View {
    @Environment(Session.self) private var session
    let receive: (String) -> Void
    /// A sheet has to show this itself.
    let fail: (String) -> Void
    @ViewBuilder let label: Title
    @State private var showing = false
    @State private var result: Result?

    private enum Result { case code(String), failure }

    var body: some View {
        Button {
            Task {
                #if DEBUG
                if session.camera.synthetic != nil { return }
                #endif
                guard DataScannerViewController.isSupported,
                      await AVCaptureDevice.requestAccess(for: .video),
                      DataScannerViewController.isAvailable else {
                    fail("The camera isn’t available. Check Settings, or do it without scanning.")
                    return
                }
                result = nil
                showing = true
            }
        } label: { label }
        .buttonStyle(.plain)
        .sheet(isPresented: $showing) {
            // Only now, because iOS can drop an alert that comes while the scanner is closing.
            defer { result = nil }
            switch result {
            case .code(let code): receive(code)
            case .failure: fail("Couldn’t scan. Try again, or do it without scanning.")
            case nil: break
            }
        } content: {
            ZStack(alignment: .topTrailing) {
                Scanner { value in
                    result = value.map(Result.code) ?? .failure
                    showing = false
                }
                Button("Close", systemImage: "xmark") { showing = false }
                    .labelStyle(.iconOnly).buttonStyle(CircleControl()).padding()
            }
            .preferredColorScheme(.dark)
        }
        .onChange(of: session.active) {
            guard !session.active else { return }
            result = nil
            showing = false
        }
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
