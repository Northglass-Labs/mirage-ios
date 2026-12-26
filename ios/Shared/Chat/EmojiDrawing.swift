import CoreText
import Foundation
import Synchronization

extension Emoji {
    private static let drawable = Mutex<[String: Bool]>([:])

    /// A newer iPhone can send an emoji this iOS version doesn't know. It would show as a box or as
    /// several pictures.
    static func canDraw(_ value: String) -> Bool {
        if let known = drawable.withLock({ $0[value] }) { return known }
        let result = draws(value)
        drawable.withLock { $0[value] = result }
        return result
    }

    private static func draws(_ value: String) -> Bool {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
        let text = NSAttributedString(string: value, attributes: [.init(kCTFontAttributeName as String): font])
        let runs = CTLineGetGlyphRuns(CTLineCreateWithAttributedString(text)) as? [CTRun] ?? []
        guard runs.count == 1, let run = runs.first, CTRunGetGlyphCount(run) == 1,
              let used = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { return false }
        var glyph = CGGlyph()
        CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
        return glyph != 0 && CTFontCopyPostScriptName(used as! CTFont) == CTFontCopyPostScriptName(font)
    }
}
