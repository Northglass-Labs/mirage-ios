import XCTest
@testable import Mirage

final class EmojiCatalogTests: XCTestCase {
    func testEveryEntryAndToneIsValidAndUnique() throws {
        let entries = try EmojiCatalog.load(canDraw: { _ in true }).sections.flatMap(\.entries)
        XCTAssertGreaterThanOrEqual(entries.count, 1_800)
        let values = entries.flatMap { [$0.value] + $0.tones }
        XCTAssertEqual(values.count, 3_944, "Every fully qualified emoji in Emoji 17.0")
        XCTAssertEqual(Set(values).count, values.count)
        XCTAssertEqual(values.filter { !Emoji.isValid($0) }, [])
        XCTAssertEqual(entries.filter(\.name.isEmpty).map(\.value), [])
        XCTAssertEqual(entries.first { $0.value == "👍" }?.tones, ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"])
        XCTAssertEqual(entries.first { $0.value == "🤝" }?.tones.count, 25)
        // New in Emoji 17: a face, and tones for two older pictures of two people.
        XCTAssertEqual(entries.first { $0.value == "\u{1FAEA}" }?.name, "distorted face")
        for pair in ["\u{1F46F}", "\u{1F93C}"] {
            let tones = try XCTUnwrap(entries.first { $0.value == pair }).tones
            XCTAssertEqual(tones.count, 25, pair)
            XCTAssertTrue(tones.contains(pair + "\u{1F3FD}"), pair)
        }
        XCTAssertEqual(Set(Emoji.defaults).subtracting(entries.map(\.value)), [])
    }

    func testTheUppermostSectionOnScreenIsTheOneMarked() throws {
        let catalog = try EmojiCatalog.load(canDraw: { _ in true })
        XCTAssertNil(catalog.section(showing: []))
        XCTAssertNil(catalog.section(showing: ["not an emoji"]))
        XCTAssertEqual(catalog.section(showing: ["😀"])?.name, catalog.sections[0].name)
        // The end of one section above the start of the next, in whatever order the list reports them.
        let animals = try XCTUnwrap(catalog.sections.first { $0.name == "Animals & Nature" })
        let food = try XCTUnwrap(catalog.sections.first { $0.name == "Food & Drink" })
        let seam = try [food.name, food.entries[0].value, XCTUnwrap(animals.entries.last).value]
        XCTAssertEqual(catalog.section(showing: seam)?.name, animals.name)
        XCTAssertEqual(catalog.section(showing: seam.reversed())?.name, animals.name)
        XCTAssertEqual(catalog.section(showing: [food.name, "not an emoji"])?.name, food.name)
        for section in catalog.sections {
            XCTAssertEqual(catalog.section(showing: section.entries.map(\.value))?.name, section.name)
        }
    }

    func testOnlyDrawableEmojiAreOffered() throws {
        let catalog = try EmojiCatalog.load(canDraw: { $0 != "🌮" && $0 != "👍🏽" })
        let entries = catalog.sections.flatMap(\.entries)
        XCTAssertFalse(entries.contains { $0.value == "🌮" })
        XCTAssertEqual(entries.first { $0.value == "👍" }?.tones.count, 4)
        XCTAssertEqual(catalog.search("🌮").count, 0)
        // This iOS version knows almost all of the list.
        let start = ContinuousClock.now
        let drawable = try EmojiCatalog.load()
        print("Catalog loaded in \(ContinuousClock.now - start)")
        XCTAssertGreaterThan(drawable.sections.flatMap(\.entries).count, 1_800)
        XCTAssertEqual(drawable.sections.count, 9)
    }

    func testSearch() throws {
        let catalog = try EmojiCatalog.load()
        for (text, emoji) in [("heart", "❤️"), ("lol", "😂"), ("birthday", "🎂"), ("taco", "🌮"), ("RED hea", "❤️"),
                              ("+1", "👍"), ("japan", "🇯🇵"), ("scotland", "🏴󠁧󠁢󠁳󠁣󠁴󠁿"), ("pinata", "🪅"), ("👍🏽", "👍")] {
            XCTAssertTrue(catalog.search(text).contains { $0.value == emoji }, text)
        }
        XCTAssertEqual(catalog.search("taco").first?.value, "🌮")
        for text in ["", "  ", "zzzz", "taco zzzz"] { XCTAssertTrue(catalog.search(text).isEmpty, text) }
    }

    func testToneNames() {
        XCTAssertEqual(EmojiCatalog.toneName("👍🏽"), "Medium skin tone")
        XCTAssertEqual(EmojiCatalog.toneName("🫱🏻‍🫲🏿"), "Light, Dark")
    }

    func testReceivedEmojiAreCheckedClosely() {
        for text in ["🏽", "🦰", "👍\u{200D}🏽", "🇦🇦", "🇽🇽", "🇿🇿", "🏴\u{E0068}\u{E0069}\u{E007F}", "🏴\u{E0067}\u{E0062}\u{E007F}",
                     "🏴󠁧󠁢󠁳󠁣󠁴󠁿\u{200D}🔥", "\u{1F1E6}\u{200D}\u{1F1E8}", "\u{1FAFF}\u{301}", "\u{E0041}", "\u{378}", "𝒜"] {
            XCTAssertFalse(Emoji.isValid(text), text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        }
        for emoji in ["👍🏽", "👩‍🦰", "🇯🇵", "🇪🇺", "🇽🇰", "🇨🇶", "🏴󠁧󠁢󠁥󠁮󠁧󠁿", "🏴󠁧󠁢󠁳󠁣󠁴󠁿", "🏴󠁧󠁢󠁷󠁬󠁳󠁿", "🏴‍☠️"] { XCTAssertTrue(Emoji.isValid(emoji), emoji) }
        // Places Unicode keeps for emoji to come. This iOS version may not know them.
        for emoji in ["\u{1FAC8}", "\u{1FAFF}", "\u{1FAFF}\u{1F3FD}", "👩\u{200D}\u{1FADD}"] {
            XCTAssertTrue(Emoji.isValid(emoji), "Newer than this list")
        }
        // Older emoji that got skin tones later. This iOS version may not know that either.
        for emoji in ["\u{1F46F}\u{1F3FD}", "\u{1F93C}\u{1F3FD}", "\u{1F46F}\u{1F3FB}\u{200D}\u{2642}\u{FE0F}",
                      "🧑🏽\u{200D}\u{1FAEF}\u{200D}🧑🏼"] {
            XCTAssertTrue(Emoji.isValid(emoji), emoji)
        }
    }

    func testTextTypedWhileLoadingIsSearchedOnceLoaded() throws {
        var search = EmojiSearch()
        search.text = "taco"
        XCTAssertTrue(search.found.isEmpty)
        search.catalog = try EmojiCatalog.load()
        XCTAssertEqual(search.found.first?.value, "🌮")
        search.text = "birthday"
        XCTAssertEqual(search.found.first?.value, "🎂")
        search.text = " "
        XCTAssertFalse(search.searching)
        XCTAssertTrue(search.found.isEmpty)
    }
}
