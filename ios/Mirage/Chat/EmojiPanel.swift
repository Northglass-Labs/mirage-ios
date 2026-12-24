import SwiftUI

/// The text can be typed before the catalog is ready.
struct EmojiSearch {
    var catalog: EmojiCatalog? { didSet { update() } }
    var text = "" { didSet { update() } }
    private(set) var found: [EmojiCatalog.Entry] = []
    var searching: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty }

    private mutating func update() { found = catalog?.search(text) ?? [] }
}

/// Every emoji this iPhone can draw, by category or search.
struct EmojiPanel: View {
    @Environment(\.dismiss) private var dismiss
    var title = "More Emoji"
    var current: String?
    var remove: (() -> Void)?
    let choose: (String) -> Void
    @State private var search = EmojiSearch()
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if let catalog = search.catalog {
                    ScrollViewReader { proxy in
                        ScrollView {
                            if search.searching {
                                if search.found.isEmpty { ContentUnavailableView.search(text: search.text) }
                                else { grid { cells(search.found) } }
                            } else {
                                grid {
                                    ForEach(catalog.sections) { section in
                                        Section { cells(section.entries) } header: { header(section.name) }
                                    }
                                }
                            }
                        }
                        .scrollDismissesKeyboard(.immediately)
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if !search.searching { categories(catalog.sections, proxy: proxy) }
                        }
                    }
                } else if failed {
                    ContentUnavailableView("Couldn’t Load Emoji", systemImage: "exclamationmark.circle")
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.ink.ignoresSafeArea())
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search.text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Emoji")
            .autocorrectionDisabled()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if let remove {
                    ToolbarItem(placement: .destructiveAction) { Button("Remove", action: remove) }
                }
            }
        }
        .task {
            do { search.catalog = try await EmojiCatalog.shared.value } catch { failed = true }
        }
    }

    private func grid(@ViewBuilder _ content: () -> some View) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 2)], spacing: 4) { content() }
            .padding(.horizontal, 12).padding(.bottom, 12)
    }

    private func header(_ name: String) -> some View {
        Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(Color.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6).padding(.top, 14)
            .accessibilityAddTraits(.isHeader)
            .id(name)
    }

    private func cells(_ entries: [EmojiCatalog.Entry]) -> some View {
        ForEach(entries) { entry in
            let selected = current.map { $0 == entry.value || entry.tones.contains($0) } ?? false
            let shown = selected ? current ?? entry.value : entry.value
            let button = Button { choose(shown) } label: {
                Text(verbatim: shown).font(.system(size: 32))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background { if selected { RoundedRectangle(cornerRadius: 12).fill(Color.lagoon) } }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.name)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if entry.tones.isEmpty {
                button
            } else {
                button.contextMenu {
                    ForEach(entry.tones, id: \.self) { tone in
                        Button("\(tone) \(EmojiCatalog.toneName(tone))") { choose(tone) }
                            .accessibilityLabel(EmojiCatalog.toneName(tone))
                    }
                }
                .accessibilityHint("Touch and hold for skin tones")
            }
        }
    }

    private func categories(_ sections: [EmojiCatalog.Section], proxy: ScrollViewProxy) -> some View {
        let icons = ["Smileys & Emotion": "face.smiling", "People & Body": "person", "Animals & Nature": "pawprint",
                     "Food & Drink": "fork.knife", "Travel & Places": "car", "Activities": "soccerball",
                     "Objects": "lightbulb", "Symbols": "heart", "Flags": "flag"]
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(sections) { section in
                    Button(section.name, systemImage: icons[section.name] ?? "circle") {
                        proxy.scrollTo(section.name, anchor: .top)
                    }
                    .labelStyle(.iconOnly).font(.system(size: 18))
                    .foregroundStyle(Color.muted)
                    .frame(minWidth: 44, minHeight: 48).contentShape(Rectangle())
                    .containerRelativeFrame(.horizontal) { width, _ in max(44, width / CGFloat(sections.count)) }
                }
            }
        }
        .buttonStyle(.plain)
        .background(Color.ink)
        .overlay(alignment: .top) { Divider() }
    }
}
