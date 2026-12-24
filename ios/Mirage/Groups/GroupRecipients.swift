import SwiftUI

/// Who gets what you send, and what changed since you started it.
struct GroupRecipients: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let reviewed: GroupDestination
    let approve: (GroupDestination) -> Void

    var body: some View {
        let current = session.destination(for: reviewed.id).flatMap { $0.details.active ? $0 : nil }
        let change = current?.change(since: reviewed)
        NavigationStack {
            Group {
                if let current {
                    List { sections(current, change: change) }.listPage()
                } else {
                    ContentUnavailableView("Not Available", systemImage: "person.2.slash",
                                           description: Text("This group isn’t available for sending."))
                }
            }
            .navigationTitle("Recipients").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let current, change != nil {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Confirm") {
                            approve(current)
                            dismiss()
                        }
                        .disabled(!current.canSend)
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() } }
                }
            }
        }
        .onAppear { session.sync() }
    }

    @ViewBuilder private func sections(_ current: GroupDestination, change: String?) -> some View {
        if change != nil || !current.canSend {
            Section {
                if let change { Label(change, systemImage: "exclamationmark.circle").foregroundStyle(Color.caution) }
                if change != nil, let notice = current.details.notice { Text(notice) }
                if !current.canSend { Text("Check the group’s members and its timer before sending.") }
            }
        }
        Section(current.title) {
            LabeledContent("Chat Timer", value: current.timerLabel)
        }
        Section(current.count) {
            ForEach(current.recipients) { person in
                HStack(spacing: 12) {
                    Initials(name: person.name, diameter: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.name)
                        if person.changed {
                            Text("Safety number changed").font(.subheadline).foregroundStyle(Color.caution)
                        }
                    }
                }
            }
        }
    }
}
