import SwiftUI
import UniformTypeIdentifiers

/// A row that opens something over the page, with what is chosen now. One that leads to another page
/// is a `NavigationLink`, and only that has a chevron.
struct ValueRow: View {
    @Environment(\.isEnabled) private var enabled
    let title: String
    let value: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LabeledContent { Text(value).foregroundStyle(Color.muted) } label: { Text(title).foregroundStyle(enabled ? Color.glow : .muted) }
                .contentShape(Rectangle())
        }
    }
}

/// The system's way to close a sheet that has nothing to cancel.
struct CloseButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26, *) { Button(role: .close, action: action) } else { Button("Close", action: action) }
    }
}

/// The system's own button. Pasting with it never makes iOS ask for permission.
struct PasteText: View {
    let receive: @MainActor @Sendable (String) -> Void

    var body: some View {
        PasteButton(supportedContentTypes: [.plainText, .url]) { providers in
            guard let provider = providers.first else { return }
            if provider.canLoadObject(ofClass: String.self) {
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    if let text { Task { @MainActor in receive(text) } }
                }
            } else if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in receive(url.absoluteString) } }
                }
            }
        }
        .buttonBorderShape(.capsule).tint(.iris)
    }
}

/// What happened, and what to do about it. The first sentence is the alert's title. A name in it needs
/// `unbroken`, because it can have a period of its own.
struct Notice: Equatable {
    let title: String
    let advice: String

    init(_ text: String) {
        guard let end = text.firstRange(of: #/[.?!][ \n]/#) else { (title, advice) = (text, ""); return }
        title = String(text[..<text.index(before: end.upperBound)])
        advice = String(text[end.upperBound...])
    }

    static func unbroken(_ name: String) -> String { name.replacing(" ", with: "\u{A0}") }
}

extension View {
    /// Shows a problem until it's confirmed.
    func alert(_ problem: Binding<String?>) -> some View {
        let notice = Notice(problem.wrappedValue ?? "")
        return alert(notice.title, isPresented: Binding(get: { problem.wrappedValue != nil },
                                                        set: { if !$0 { problem.wrappedValue = nil } })) {
            Button("OK") { problem.wrappedValue = nil }
        } message: { if !notice.advice.isEmpty { Text(notice.advice) } }
        .systemButtons()
    }
}
