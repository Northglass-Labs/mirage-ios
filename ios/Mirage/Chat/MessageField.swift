import SwiftUI
import UniformTypeIdentifiers

/// The message field. SwiftUI's own offers Paste only for text.
struct MessageField: UIViewRepresentable {
    static let lines = 5

    @Binding var text: String
    @Binding var typing: Bool
    /// Nil while no photo can be added.
    let paste: (([NSItemProvider]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.accessibilityLabel = "Message"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        context.coordinator.field = self
        view.pastePhotos = paste
        // Setting the same text again would end what an input method is composing.
        if view.text != text { view.text = text }
        view.isEditable = context.environment.isEnabled
        guard typing != view.isFirstResponder else { return }
        // The keyboard changes the layout, which mustn't happen during an update.
        Task { @MainActor [coordinator = context.coordinator] in
            let wanted = coordinator.field.typing
            if wanted, !view.isFirstResponder, view.isEditable { view.becomeFirstResponder() }
            else if !wanted, view.isFirstResponder { view.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: TextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let line = view.font?.lineHeight ?? 20, limit = (line * CGFloat(Self.lines)).rounded(.up)
        let height = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        view.isScrollEnabled = height > limit
        return CGSize(width: width, height: min(max(height, line.rounded(.up)), limit))
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var field: MessageField
        init(_ field: MessageField) { self.field = field }

        func textViewDidChange(_ view: UITextView) {
            field.text = view.text
            // The draft can refuse a change, as while it is being sent.
            if view.markedTextRange == nil, field.text != view.text { view.text = field.text }
            view.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ view: UITextView) { if !field.typing { field.typing = true } }
        func textViewDidEndEditing(_ view: UITextView) { if field.typing { field.typing = false } }
    }

    final class TextView: UITextView {
        var pastePhotos: (([NSItemProvider]) -> Void)?

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), isEditable, pastePhotos != nil, UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            guard let pastePhotos, UIPasteboard.general.hasImages else { return super.paste(sender) }
            let photos = Self.photos(in: UIPasteboard.general.itemProviders)
            if photos.isEmpty { super.paste(sender) } else { pastePhotos(photos) }
        }

        /// A copied photo often comes with its address or name as text. The photo is what was meant.
        static func photos(in items: [NSItemProvider]) -> [NSItemProvider] {
            items.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        }
    }
}

extension LibraryFile {
    private struct Item: @unchecked Sendable { let provider: NSItemProvider }

    /// Fetches at once, because the clipboard may hold something else by the time its turn comes.
    @MainActor static func loader(for provider: NSItemProvider, in vault: Vault) -> LibraryTray.Load {
        let item = Item(provider: provider)
        let load = loader(in: vault) {
            try await withCheckedThrowingContinuation { continuation in
                _ = item.provider.loadTransferable(type: LibraryFile.self) { continuation.resume(with: $0) }
            }
        }
        let file = Task { try await load() }
        return { try await withTaskCancellationHandler { try await file.value } onCancel: { file.cancel() } }
    }
}
