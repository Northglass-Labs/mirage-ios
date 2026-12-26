import Foundation

enum MessageTime {
    static func short(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "Now" }
        return minutes < 60 ? "\(minutes)m" : date.formatted(date: .omitted, time: .shortened)
    }

    static func age(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1_440 { return "\(minutes / 60)h" }
        if minutes < 10_080 { return "\(minutes / 1_440)d" }
        return "\(minutes / 10_080)w"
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
