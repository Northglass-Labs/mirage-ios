import SwiftUI

struct RecipientCount: View {
    let target: GroupDestination
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                Text(target.count)
                Image(systemName: "chevron.right").font(.caption.bold())
            }
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(target.count)
        .accessibilityHint("Show who will receive this")
    }
}

struct GroupRecipients: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let reviewed: GroupDestination
    let approve: (GroupDestination) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                if let current = session.destination(for: reviewed.id), current.details.active {
                    let change = current.change(since: reviewed)
                    VStack(alignment: .leading, spacing: 18) {
                        Text(current.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        if let change {
                            Label(change, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                            if let notice = current.details.notice { Text(notice) }
                        }
                        Label("Chat timer · \(current.timerLabel)", systemImage: "timer")
                            .foregroundStyle(Color.muted)
                        Text(current.count).font(.headline)
                        ForEach(current.recipients) { person in
                            HStack(spacing: 12) {
                                Initials(name: person.name)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(person.name).font(.headline)
                                    Text(person.status).font(.subheadline)
                                        .foregroundStyle(person.verified ? Color.muted : .orange)
                                }
                            }
                        }
                        if change != nil && current.canSend {
                            Button("Confirm changes") {
                                approve(current)
                                dismiss()
                            }
                            .buttonStyle(PrimaryAction())
                        } else if !current.canSend {
                            Text("Check membership, verification and the timer in this chat before sending.")
                                .foregroundStyle(Color.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                } else {
                    Text("This group isn’t available for sending.").padding()
                }
            }
            .background(Color.ink.ignoresSafeArea())
            .navigationTitle("Recipients").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    let target = session.destination(for: reviewed.id)
                    Button(target?.change(since: reviewed) == nil ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .onAppear { session.sync() }
    }
}
