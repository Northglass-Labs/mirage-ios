import Foundation

/// Every emoji this iPhone can draw, from the list that `scripts/build-emoji` makes.
struct EmojiCatalog: Sendable {
    struct Entry: Identifiable, Sendable {
        let value: String
        let name: String
        /// The same emoji in each skin tone.
        let tones: [String]
        fileprivate let nameWords: [String]
        fileprivate let keywords: [String]
        var id: String { value }
    }

    struct Section: Identifiable, Sendable {
        let name: String
        let entries: [Entry]
        var id: String { name }
    }

    private struct Group: Decodable {
        struct Item: Decodable {
            let value: String
            let name: String
            let keywords: [String]
            let tones: [String]?
        }
        let name: String
        let entries: [Item]
    }

    let sections: [Section]
    /// Where each emoji and each section's name is, as an index into `sections`.
    private let places: [String: Int]

    init(sections: [Section]) {
        self.sections = sections
        var places: [String: Int] = [:]
        for (index, section) in sections.enumerated() {
            places[section.name] = index
            for entry in section.entries { places[entry.value] = index }
        }
        self.places = places
    }

    /// The uppermost section that any of these emoji or section names belongs to.
    func section(showing ids: [String]) -> Section? {
        ids.compactMap { places[$0] }.min().map { sections[$0] }
    }

    /// Made once, away from the screen. A panel that opens later finds it ready.
    static let shared = Task.detached(priority: .userInitiated) { try load() }

    static func load() throws -> EmojiCatalog { try load(canDraw: Emoji.canDraw) }

    static func load(canDraw: (String) -> Bool) throws -> EmojiCatalog {
        guard let url = Bundle.main.url(forResource: "Emoji", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let groups = try JSONDecoder().decode([Group].self, from: Data(contentsOf: url))
        return EmojiCatalog(sections: groups.map { group in
            Section(name: group.name, entries: group.entries.compactMap { item in
                guard canDraw(item.value) else { return nil }
                return Entry(value: item.value, name: item.name, tones: (item.tones ?? []).filter(canDraw),
                             nameWords: words(item.name), keywords: item.keywords.flatMap(words))
            })
        }.filter { !$0.entries.isEmpty })
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber && $0 != "+" && $0 != "-" }.map(String.init)
    }

    /// Every word has to begin a word of the name or a keyword. Whole words of a name come first.
    func search(_ text: String) -> [Entry] {
        let entries = sections.lazy.flatMap(\.entries)
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = entries.first(where: { $0.value == typed || $0.tones.contains(typed) }) { return [match] }
        let wanted = Self.words(typed)
        guard !wanted.isEmpty else { return [] }
        var found: [[Entry]] = [[], [], [], []]
        for entry in entries {
            let ranks = wanted.map { word in
                if entry.nameWords.contains(word) { return 0 }
                if entry.keywords.contains(word) { return 1 }
                if entry.nameWords.contains(where: { $0.hasPrefix(word) }) { return 2 }
                return entry.keywords.contains { $0.hasPrefix(word) } ? 3 : 4
            }
            if let rank = ranks.max(), rank < found.count { found[rank].append(entry) }
        }
        return found.flatMap { $0 }
    }

    /// "Medium skin tone", or one tone for each person.
    static func toneName(_ value: String) -> String {
        let names = ["Light", "Medium-light", "Medium", "Medium-dark", "Dark"]
        let tones = value.unicodeScalars.filter(\.properties.isEmojiModifier).map { names[Int($0.value) - 0x1F3FB] }
        return tones.count == 1 ? "\(tones[0]) skin tone" : tones.joined(separator: ", ")
    }
}
