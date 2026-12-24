import SwiftUI

extension ChatItem {
    /// Both phones can name it. One that failed never reached anybody, and a snap has to be opened first.
    var canAnswer: Bool { reference != nil && !isNotice && status != .failed && !(isSnap && isUnread) }

    /// Only for what you sent. For anything else there is nothing you may know.
    var hasDetails: Bool { outgoing && !isNotice }
}

enum MessageTime {
    static func short(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "Now" }
        return minutes < 60 ? "\(minutes)m" : date.formatted(date: .omitted, time: .shortened)
    }

    static func full(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "Today \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(time)"
        }
        return "\(date.formatted(.dateTime.day().month())) \(time)"
    }

    static func left(until deadline: Date, now: Date) -> String {
        let seconds = max(0, deadline.timeIntervalSince(now))
        if seconds < 60 { return "Less than a minute" }
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3_600 ? [.minutes] : seconds < 86_400
            ? [.hours, .minutes] : [.days, .hours]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .wide, maximumUnitCount: 2))
    }
}

/// One check for sent, two for delivered, filled when somebody has read it.
struct StageMark: View {
    let stage: ChatItem.Stage
    var size: CGFloat = 13

    var body: some View {
        Group {
            switch stage {
            case .sending:
                Circle().stroke(style: StrokeStyle(lineWidth: size * 0.1, dash: [size * 0.16, size * 0.16]))
                    .frame(width: size, height: size)
            case .sent: check("checkmark.circle")
            case .delivered: pair("checkmark.circle", behind: "circle")
            case .read: pair("checkmark.circle.fill", behind: "circle.fill")
            case .failed: Image(systemName: "exclamationmark.circle.fill").font(.system(size: size))
            }
        }
        .accessibilityHidden(true)
    }

    private func check(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: size, weight: .medium))
    }

    /// The front circle cuts its shape out of the one behind it, on any background.
    private func pair(_ name: String, behind: String) -> some View {
        ZStack(alignment: .leading) {
            check(behind).mask {
                ZStack(alignment: .leading) {
                    Rectangle().padding(-2)
                    Circle().frame(width: size * 1.3, height: size * 1.3)
                        .offset(x: size * 0.42).blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            check(name).padding(.leading, size * 0.56)
        }
    }
}

/// The part of a message's time that is left.
struct TimerMark: View {
    let start: Date
    let end: Date
    let now: Date
    var size: CGFloat = 13

    static func left(start: Date, end: Date, now: Date) -> Double {
        let total = end.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(1, max(0, end.timeIntervalSince(now) / total))
    }

    var body: some View {
        let left = Self.left(start: start, end: end, now: now), line = size * 0.11
        ZStack {
            Circle().trim(from: 0, to: 1 - left)
                .stroke(style: StrokeStyle(lineWidth: line, dash: [line * 0.9, line * 1.4]))
                .rotationEffect(.degrees(-90))
            Circle().trim(from: 1 - left, to: 1).stroke(style: StrokeStyle(lineWidth: line))
                .rotationEffect(.degrees(-90))
            Capsule().frame(width: line, height: size * 0.36).offset(y: -size * 0.18)
                .rotationEffect(.degrees(360 * (1 - left)))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Time, timer and state, for the corner of a bubble.
struct BubbleMarks: View {
    let item: ChatItem
    @ScaledMetric(relativeTo: .caption) private var size = 13.0

    private var start: Date? { item.outgoing ? item.sent : item.seenAt }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            HStack(spacing: 5) {
                Text(MessageTime.short(item.sent, now: context.date)).monospacedDigit()
                if let end = item.deadline, let start {
                    TimerMark(start: start, end: end, now: context.date, size: size)
                }
                if let stage = item.stage { StageMark(stage: stage, size: size) }
            }
        }
        .font(.caption).lineLimit(1).fixedSize()
    }

    /// Invisible room for the marks at the end of a text's last line. It only has to be wide enough.
    static func room(for item: ChatItem, now: Date = .now) -> Text {
        let time = MessageTime.short(item.sent, now: now).map { $0.isWhitespace ? "\u{a0}" : String($0) }.joined()
        let marks = (item.deadline == nil ? 0 : 3) + (item.stage == nil ? 0 : 4)
        // Spaces at the end of a line take no room, so digits do.
        return Text(verbatim: "\u{2003}" + time + String(repeating: "0", count: marks))
            .font(.caption).foregroundStyle(.clear)
    }

    /// Right-to-left text ends where the marks would go, so they get a line of their own.
    static func shareLine(with text: String) -> Bool {
        !text.unicodeScalars.contains {
            (0x590...0x8FF).contains($0.value) || (0xFB1D...0xFDFF).contains($0.value)
                || (0xFE70...0xFEFF).contains($0.value) || (0x10800...0x10FFF).contains($0.value)
                || (0x1E800...0x1EFFF).contains($0.value)
        }
    }
}

/// What a message answers. It shows only what this phone still has.
struct Quote: View {
    @Environment(Session.self) private var session
    let original: ChatItem?
    let name: String?
    /// On the bright bubble of your own message.
    var bright = false
    @State private var picture: CGImage?

    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 1.5).fill(bright ? Color.ink.opacity(0.7) : .glow).frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                if let original, let name {
                    Text(verbatim: name).font(.footnote.bold()).lineLimit(1)
                    text(of: original).font(.subheadline).lineLimit(3)
                } else {
                    Text("Original message no longer here").font(.subheadline).italic()
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 6)
            if let picture {
                Image(decorative: picture, scale: 1).resizable().scaledToFill()
                    .frame(width: 42, height: 42).clipShape(RoundedRectangle(cornerRadius: 7))
                    .padding(.vertical, 5)
            }
            Spacer(minLength: 0)
        }
        .padding(.trailing, 8)
        .fixedSize(horizontal: false, vertical: true)
        .background((bright ? Color.ink : .white).opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .task(id: PictureID(item: original?.id, generation: session.viewer.generation, seen: original?.isUnread == false)) {
            await load()
        }
    }

    private struct PictureID: Hashable {
        let item: UUID?
        let generation: UUID
        let seen: Bool
    }

    @ViewBuilder private func text(of item: ChatItem) -> some View {
        switch item.content {
        // Reading it here wouldn't count as reading it, and its timer wouldn't start.
        case .text(let body): Text(verbatim: item.isUnread ? "Unread message" : body)
        case .photo: Label("Photo", systemImage: "photo")
        case .video: Label("Video", systemImage: "video")
        case .setting, .savedNotice: EmptyView()
        }
    }

    private func load() async {
        picture = nil
        guard let original, !original.isUnread else { return }
        switch original.content {
        case .photo(.saved, nil): picture = try? await session.viewer.preview(original.id, in: original.conversation)
        case .video(.saved, _, _): picture = try? await session.viewer.frame(of: original.id, in: original.conversation)
        case .photo, .video, .text, .setting, .savedNotice: break
        }
        if Task.isCancelled { picture = nil }
    }
}

/// Everything you may know about something you sent.
struct MessageDetails: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let item: ChatItem

    struct Person: Identifiable, Equatable {
        let id: UUID
        let name: String
        let at: Date?
    }

    /// Everyone the item was sent to, by how far it got.
    static func people(_ item: ChatItem, name: (UUID) -> String)
        -> (read: [Person], delivered: [Person], sent: [Person], waiting: [Person], failed: [Person]) {
        func date(_ time: Int64) -> Date { Date(timeIntervalSince1970: Double(time) / 1000) }
        let read = item.readers.map { Person(id: $0.id, name: name($0.id), at: $0.at.map(date)) }
        let delivered = item.receivers.map { Person(id: $0.id, name: name($0.id), at: date($0.at)) }
        let known = Set((read + delivered).map(\.id))
        let statuses = item.group == nil ? [item.peer: item.status ?? .sent] : item.progress?.recipients ?? [:]
        func rest(_ wanted: Set<SendStatus>) -> [Person] {
            statuses.filter { wanted.contains($0.value) && !known.contains($0.key) }
                .map { Person(id: $0.key, name: name($0.key), at: nil) }
                .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        }
        return (read, delivered, rest([.sent]), rest([.queued, .partial]), rest([.failed]))
    }

    private func name(_ person: UUID) -> String {
        guard case .group(let id) = item.conversation else { return session.friend(person)?.name ?? "Your friend" }
        return session.details(for: id)?.name(person) ?? "Member"
    }

    var body: some View {
        let people = Self.people(item, name: name)
        let reactors = Reactor.list(item, me: session.inbox.card?.id, name: name)
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 14) {
                            fact("Sent", MessageTime.full(item.sent, now: context.date))
                            if let deadline = item.deadline {
                                fact("Disappears in", MessageTime.left(until: deadline, now: context.date))
                            } else {
                                fact("Disappears", "No deletion")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16).background(Color.lagoon.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
                        section(item.isSnap ? "Opened by" : "Read by", .read, people.read, now: context.date)
                        section("Delivered to", .delivered, people.delivered, now: context.date)
                        section("Sent to", .sent, people.sent, now: context.date)
                        section("Waiting to send", .sending, people.waiting, now: context.date)
                        section("Not sent", .failed, people.failed, now: context.date)
                        if !reactors.isEmpty {
                            group("Reactions") {
                                ForEach(reactors) { person in
                                    row(person.name) { EmojiMark(emoji: person.emoji).font(.title3) }
                                }
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .background(Color.ink.ignoresSafeArea())
            .navigationTitle("Message details").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            Text(value).font(.subheadline).foregroundStyle(Color.muted)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func section(_ title: String, _ stage: ChatItem.Stage, _ people: [Person], now: Date) -> some View {
        if !people.isEmpty {
            group(title, stage) {
                ForEach(people) { person in
                    row(person.name) {
                        if let at = person.at {
                            Text(MessageTime.full(at, now: now)).font(.subheadline).foregroundStyle(Color.muted)
                        }
                    }
                }
            }
        }
    }

    private func group(_ title: String, _ stage: ChatItem.Stage? = nil,
                       @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text(title).font(.headline)
                if let stage { StageMark(stage: stage, size: 15) }
            }
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { rows() }
                .background(Color.lagoon.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
        }
    }

    private func row(_ name: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 12) {
            Initials(name: name)
            Text(verbatim: name).font(.body.weight(.medium))
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}
