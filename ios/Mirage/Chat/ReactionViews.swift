import CoreText
import SwiftUI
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

/// What to show under an item. Removed reactions don't count.
struct ReactionSummary: Equatable {
    struct Count: Equatable, Identifiable {
        /// Nil for every emoji this iPhone can't draw.
        let emoji: String?
        var people = 0
        var mine = false
        var id: String { emoji ?? "" }

        var label: String {
            let name = emoji ?? "Emoji this iPhone can’t show"
            return "\(name), \(people) reaction\(people == 1 ? "" : "s")\(mine ? ", including yours" : "")"
        }
    }

    static let limit = 4
    let counts: [Count]
    var shown: ArraySlice<Count> { counts.prefix(Self.limit) }
    /// How many more kinds of emoji there are.
    var more: Int { max(0, counts.count - Self.limit) }
    var label: String {
        (shown.map(\.label) + (more > 0 ? ["\(more) more emoji"] : [])).joined(separator: ". ")
    }

    init?(_ item: ChatItem, me: UUID?) {
        var counts: [String?: Count] = [:]
        for (person, reaction) in item.reactions ?? [:] {
            guard let emoji = reaction.emoji else { continue }
            let drawn = Emoji.canDraw(emoji) ? emoji : nil
            counts[drawn, default: Count(emoji: drawn)].people += 1
            if person == me { counts[drawn]?.mine = true }
        }
        guard !counts.isEmpty else { return nil }
        // Ties keep one order on every refresh.
        func place(_ count: Count) -> Int {
            count.emoji.map { Emoji.defaults.firstIndex(of: $0) ?? Emoji.defaults.count } ?? .max
        }
        self.counts = counts.values.sorted {
            if $0.people != $1.people { return $0.people > $1.people }
            return (place($0), $0.id) < (place($1), $1.id)
        }
    }
}

struct Reactor: Equatable, Identifiable {
    let id: UUID
    let name: String
    let emoji: String?

    static func list(_ item: ChatItem, me: UUID?, name: (UUID) -> String) -> [Self] {
        (item.reactions ?? [:]).compactMap { person, reaction in
            guard let emoji = reaction.emoji else { return nil }
            return Self(id: person, name: person == me ? "You" : name(person), emoji: Emoji.canDraw(emoji) ? emoji : nil)
        }
        .sorted {
            if ($0.id == me) != ($1.id == me) { return $0.id == me }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }
}

/// An emoji, or a sign that this iPhone can't show it.
struct EmojiMark: View {
    let emoji: String?

    var body: some View {
        if let emoji { Text(verbatim: emoji) }
        else { Image(systemName: "questionmark.circle.dashed").foregroundStyle(Color.muted) }
    }
}

struct ReactionCounts: View {
    let summary: ReactionSummary
    /// On the edge of a bubble, which must not shine through.
    var solid = false
    /// Lists who reacted, in a group.
    var show: (() -> Void)?

    var body: some View {
        if let show {
            Button(action: show) {
                chips
                    // A full touch target without a taller row.
                    .padding(.vertical, 9).contentShape(Rectangle()).padding(.vertical, -9)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(summary.label)
            .accessibilityHint("Show who reacted")
        } else {
            chips.accessibilityElement(children: .ignore).accessibilityLabel(summary.label)
        }
    }

    private var chips: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { content }
            VStack(alignment: .leading, spacing: 4) { content }
        }
        .font(.footnote)
    }

    @ViewBuilder private var content: some View {
        ForEach(summary.shown) { count in
            HStack(spacing: 4) {
                EmojiMark(emoji: count.emoji)
                if count.people > 1 { Text("\(count.people)").fontWeight(.semibold).monospacedDigit() }
            }
            .chip(mine: count.mine, solid: solid)
        }
        if summary.more > 0 { Text("+\(summary.more)").fontWeight(.semibold).chip(mine: false, solid: solid) }
    }
}

private extension View {
    func chip(mine: Bool, solid: Bool) -> some View {
        fixedSize().foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(mine ? Color.lagoon : .white.opacity(solid ? 0.16 : 0.1), in: Capsule())
            .overlay { if mine { Capsule().strokeBorder(Color.glow, lineWidth: 1.5) } }
            .background { if solid { Capsule().fill(Color.ink).padding(-2) } }
    }
}

struct ReactorList: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let item: ChatItem

    var body: some View {
        let people = Reactor.list(item, me: session.inbox.card?.id) { person in
            guard case .group(let id) = item.conversation else { return session.friend(person)?.name ?? "Your friend" }
            return session.details(for: id)?.name(person) ?? "Member"
        }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(people) { person in
                        HStack(spacing: 12) {
                            Initials(name: person.name)
                            Text(verbatim: person.name).font(.headline)
                            Spacer(minLength: 8)
                            EmojiMark(emoji: person.emoji).font(.title2)
                                .accessibilityLabel(person.emoji ?? "Emoji this iPhone can’t show")
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if people.isEmpty { Text("No reactions").foregroundStyle(Color.muted) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .background(Color.ink.ignoresSafeArea())
            .navigationTitle("Reactions").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The held row reports where it is.
struct ItemMenuAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// Shows the menu over the conversation, at the held row.
struct ItemMenuHost<Menu: View>: ViewModifier {
    let controls: ThreadControls
    @ViewBuilder let menu: (ThreadControls.Menu, CGRect) -> Menu

    func body(content: Content) -> some View {
        let open = controls.menu
        content.overlayPreferenceValue(ItemMenuAnchor.self) { anchor in
            let lost = open != nil && anchor == nil
            GeometryReader { geometry in
                if let anchor, let open {
                    menu(open, geometry[anchor]).transition(.opacity)
                }
            }
            // The lazy list can drop the row. A menu that nobody sees must not block the conversation.
            .task(id: lost) {
                if lost, !Task.isCancelled { controls.menu = nil }
            }
        }
    }
}

/// The reaction bar above a held item, with room for actions below it.
struct ItemMenu<Actions: View>: View {
    let frame: CGRect
    let trailing: Bool
    let support: ReactionSupport
    let mine: String?
    /// Who has to update before a reaction can reach anybody.
    let audience: String
    /// Nil removes the current reaction.
    let choose: (String?) -> Void
    let more: () -> Void
    let close: () -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        ZStack {
            Path { path in
                // Beyond the edges, to cover the safe areas.
                path.addRect(CGRect(x: -500, y: -500, width: 4000, height: 4000))
                path.addRoundedRect(in: frame.insetBy(dx: -4, dy: -4), cornerSize: CGSize(width: 22, height: 22))
            }
            .fill(Color.ink.opacity(0.72), style: FillStyle(eoFill: true))
            .contentShape(Rectangle())
            .onTapGesture(perform: close)
            .accessibilityElement()
            .accessibilityLabel("Close menu")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, close)
            .accessibilitySortPriority(-1)
            ItemMenuLayout(frame: frame, trailing: trailing) {
                VStack { top }
                VStack(spacing: 0) { actions }
                    .fixedSize(horizontal: true, vertical: false)
                    .background(Color.lagoon, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
        .onAppear {
            AccessibilityNotification.ScreenChanged().post()
            if support == .ready { _ = EmojiCatalog.shared } // Ready before the panel opens
        }
    }

    @ViewBuilder private var top: some View {
        switch support {
        case .ready:
            ViewThatFits(in: .horizontal) {
                bar
                ScrollView(.horizontal, showsIndicators: false) { bar }
            }
            .background(Color.lagoon, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
            .clipShape(Capsule())
        case .needsUpdate:
            Label("Ask \(audience) to update Mirage to react.", systemImage: "arrow.up.circle.fill")
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.lagoon, in: RoundedRectangle(cornerRadius: 22))
        case .unavailable: EmptyView()
        }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            ForEach(Emoji.defaults, id: \.self) { emoji in
                let selected = emoji == mine
                Button { choose(selected ? nil : emoji) } label: {
                    Text(verbatim: emoji).font(.system(size: 27))
                        .frame(width: 44, height: 44)
                        .background { if selected { Circle().fill(Color.glow) } }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(emoji)
                .accessibilityHint(selected ? "Remove your reaction" : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Button(action: more) {
                Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.glow)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("More emoji")
        }
        .buttonStyle(.plain)
        .padding(5)
    }
}

/// A line of information in the menu of a held item.
struct MenuNote: View {
    let text: String
    let icon: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.subheadline).foregroundStyle(Color.muted)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(width: 270)
    }
}

struct MenuAction: View {
    let title: String
    let icon: String
    var destructive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 24) {
                Text(title)
                Spacer(minLength: 0)
                Image(systemName: icon).accessibilityHidden(true)
            }
            .font(.body.weight(.medium))
            .foregroundStyle(destructive ? Color(red: 1, green: 0.5, blue: 0.48) : .white)
            .padding(.horizontal, 16).frame(minWidth: 150, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Places the bar above the item and the actions below it. Everything stays on screen, over the item
/// if it has to.
struct ItemMenuLayout: Layout {
    static let margin: CGFloat = 8
    static let gap: CGFloat = 8
    let frame: CGRect
    let trailing: Bool

    static func place(item: CGRect, trailing: Bool, bar: CGSize, actions: CGSize,
                      in screen: CGSize) -> (bar: CGPoint, actions: CGPoint) {
        func x(_ width: CGFloat) -> CGFloat {
            max(margin, min(trailing ? item.maxX - width : item.minX, screen.width - margin - width))
        }
        let bottom = screen.height - margin
        let below = actions.height > 0 ? actions.height + gap : 0
        // Without room above, both go below.
        let above = item.minY - gap - bar.height
        let start = above >= margin ? above : item.maxY + gap
        let barY = max(margin, min(start, bottom - below - bar.height))
        let actionsY = max(barY + (bar.height > 0 ? bar.height + gap : 0), min(item.maxY + gap, bottom - actions.height))
        return (CGPoint(x: x(bar.width), y: barY), CGPoint(x: x(actions.width), y: actionsY))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let room = ProposedViewSize(width: bounds.width - 2 * Self.margin, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(room) }
        guard sizes.count == 2 else { return }
        let spots = Self.place(item: frame, trailing: trailing, bar: sizes[0], actions: sizes[1], in: bounds.size)
        for (view, (spot, size)) in zip(subviews, zip([spots.bar, spots.actions], sizes)) {
            view.place(at: CGPoint(x: bounds.minX + spot.x, y: bounds.minY + spot.y), proposal: ProposedViewSize(size))
        }
    }
}
