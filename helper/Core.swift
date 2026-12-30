import Foundation

struct Options: Codable, Equatable {
    var preventDisplay = true
    var allowDisplaySleepWhenLocked = false
    var preventSystem = true
    var preventDisk = true
    var preventSleepOnAC = false
    var batteryLimit = 0
    var ignoreBatteryLimitOnPower = false
    var startOnLaunch = false
    var startOnPower = false
    var decaffeinatePausesSchedules = false
    var showMenuBar = true
    var hideWhenInactive = false
}

struct Schedule: Codable, Equatable {
    var day: String
    var from: String
    var to: String
    var paused = false
    var running = false
}

enum Reason: Codable, Equatable {
    case indefinitely
    case duration(endsAt: Date, seconds: Int)
    case until(endsAt: Date)
    case app(name: String, pid: Int32, startedAt: Date)
    case schedule(day: String, from: String, to: String, endsAt: Date)

    var endsAt: Date? {
        switch self {
        case .duration(let end, _), .until(let end), .schedule(_, _, _, let end): return end
        case .indefinitely, .app: return nil
        }
    }

    var scheduledDay: String? {
        if case .schedule(let day, _, _, _) = self { return day }
        return nil
    }
}

struct CoffeeError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

let dayNames = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
let durationPresets: [(label: String, seconds: Int)] = [
    ("10 Minutes", 600), ("30 Minutes", 1800), ("1 Hour", 3600), ("2 Hours", 7200),
    ("4 Hours", 14400), ("8 Hours", 28800), ("12 Hours", 43200),
]
private let maxDuration = 365 * 86400

func groups(_ pattern: String, in text: String) -> [[String?]] {
    let regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
        (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}

func checkedDuration(hours: Int, minutes: Int, seconds: Int) throws -> Int {
    guard hours >= 0, minutes >= 0, seconds >= 0 else {
        throw CoffeeError("Use whole numbers for hours, minutes and seconds")
    }
    guard hours <= maxDuration, minutes <= maxDuration, seconds <= maxDuration else {
        throw CoffeeError("Enter a year or less")
    }
    let total = hours * 3600 + minutes * 60 + seconds
    guard total > 0 else { throw CoffeeError("Enter a duration longer than zero") }
    guard total <= maxDuration else { throw CoffeeError("Enter a year or less") }
    return total
}

func parseDurationFields(hours: String, minutes: String, seconds: String) throws -> Int {
    let values = try [hours, minutes, seconds].map { raw -> Int in
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return 0 }
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text) else {
            throw CoffeeError("Use whole numbers for hours, minutes and seconds")
        }
        return value
    }
    return try checkedDuration(hours: values[0], minutes: values[1], seconds: values[2])
}

/// Reads "1h 30m", "90 minutes", "1:30" or a bare number of minutes.
func parseDuration(_ raw: String) throws -> Int {
    let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
    let invalid = CoffeeError("Try a duration like 1h 30m")
    if let match = groups(#"^(\d{1,6}):(\d{2})$"#, in: text).first {
        return try checkedDuration(hours: Int(match[1]!)!, minutes: Int(match[2]!)!, seconds: 0)
    }
    if let match = groups(#"^\d{1,8}$"#, in: text).first {
        return try checkedDuration(hours: 0, minutes: Int(match[0]!)!, seconds: 0)
    }
    let unit = #"(\d{1,8})\s*(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)"#
    guard !groups("^(?:" + unit + #"[\s,]*)+$"#, in: text).isEmpty else { throw invalid }
    var hours = 0, minutes = 0, seconds = 0
    for match in groups(unit, in: text) {
        let value = Int(match[1]!)!
        switch match[2]!.first {
        case "h": hours += value
        case "m": minutes += value
        default: seconds += value
        }
    }
    return try checkedDuration(hours: hours, minutes: minutes, seconds: seconds)
}

/// Reads "5pm", "17:30" or "17.30". Without a day, the next time the clock shows it.
func parseTime(_ raw: String, day: Date? = nil, now: Date, calendar: Calendar = .current) throws -> Date {
    let text = raw.trimmingCharacters(in: .whitespaces)
    let invalid = CoffeeError("Try a time like 5pm or 17:30")
    guard let match = groups(#"^(\d{1,2})(?:[:.](\d\d))? *(am|pm)?$"#, in: text).first else { throw invalid }
    let typedHour = Int(match[1]!)!, minute = Int(match[2] ?? "0")!
    let half = match[3]?.lowercased()
    guard minute < 60, typedHour <= (half == nil ? 24 : 12), half == nil || typedHour > 0 else { throw invalid }
    var hour = typedHour
    if half == "pm", hour < 12 { hour += 12 }
    if half == "am", hour == 12 { hour = 0 }
    guard hour < 24 || minute == 0 else { throw invalid }

    var parts = calendar.dateComponents([.year, .month, .day], from: day ?? now)
    parts.hour = hour
    parts.minute = minute
    guard var target = calendar.date(from: parts) else { throw invalid }
    if day != nil {
        guard target > now else { throw CoffeeError("That time has already passed") }
        return target
    }
    let explicit = half != nil || hour > 12 || match[1]!.hasPrefix("0")
    while target <= now {
        target = calendar.date(byAdding: explicit ? .day : .hour, value: explicit ? 1 : 12, to: target)!
    }
    return target
}

private func dayIndex(_ word: String) -> Int? {
    guard word.count >= 3 else { return nil }
    let singular = word.hasSuffix("days") ? String(word.dropLast()) : word
    return dayNames.firstIndex { $0.hasPrefix(singular) }
}

func minutes(_ clock: String) -> Int {
    let parts = clock.split(separator: ":").compactMap { Int($0) }
    return parts.count == 2 ? parts[0] * 60 + parts[1] : 0
}

/// Reads "Monday and Thursday from 09:00 to 14:00", "weekdays 9:00-17:00" or "every day except Sunday ...".
func parseSchedule(_ raw: String) throws -> [Schedule] {
    let text = raw.lowercased()
    let times = groups(#"(?<!\d)(\d{1,2})[:.](\d{2})(?!\d)"#, in: text)
    guard times.count == 2 else { throw CoffeeError("Add a start and end time, like 09:00 to 17:00") }
    let clocks = try times.map { match -> String in
        let hour = Int(match[1]!)!, minute = Int(match[2]!)!
        guard hour < 24, minute < 60 else { throw CoffeeError("Use times between 00:00 and 23:59") }
        return String(format: "%02d:%02d", hour, minute)
    }
    guard minutes(clocks[0]) < minutes(clocks[1]) else {
        throw CoffeeError("The end time must be later the same day")
    }

    let words = groups(#"[a-z]+|-|–"#, in: text).compactMap { $0[0] }
    var days = Set<Int>()
    for (index, word) in words.enumerated() {
        if ["weekday", "weekdays"].contains(word) { days.formUnion(0...4) }
        if ["weekend", "weekends"].contains(word) { days.formUnion(5...6) }
        guard let day = dayIndex(word) else { continue }
        days.insert(day)
        if index + 2 < words.count, ["to", "through", "until", "-", "–"].contains(words[index + 1]),
            let last = dayIndex(words[index + 2]) {
            var next = day
            while next != last {
                next = (next + 1) % 7
                days.insert(next)
            }
        }
    }
    if words.contains("except") {
        guard !days.isEmpty else { throw CoffeeError("Name the days to leave out") }
        days = Set(0...6).subtracting(days)
        guard !days.isEmpty else { throw CoffeeError("That leaves no days") }
    } else if days.isEmpty {
        days = Set(0...6)
    }
    return days.sorted().map { Schedule(day: dayNames[$0], from: clocks[0], to: clocks[1]) }
}

func daysLabel(_ schedules: [Schedule]) -> String {
    switch schedules.map(\.day) {
    case dayNames: return "Every day"
    case Array(dayNames[0...4]): return "Weekdays"
    case Array(dayNames[5...6]): return "Weekends"
    case let days: return days.map(\.capitalized).joined(separator: ", ")
    }
}

func dayName(of date: Date, calendar: Calendar = .current) -> String {
    dayNames[(calendar.component(.weekday, from: date) + 5) % 7]
}

/// When the schedule ends, if now is inside it.
func scheduleEnd(_ schedule: Schedule, now: Date, calendar: Calendar = .current) -> Date? {
    guard schedule.day == dayName(of: now, calendar: calendar) else { return nil }
    let clock = calendar.dateComponents([.hour, .minute], from: now)
    let current = clock.hour! * 60 + clock.minute!
    guard current >= minutes(schedule.from), current < minutes(schedule.to) else { return nil }
    var parts = calendar.dateComponents([.year, .month, .day], from: now)
    parts.hour = minutes(schedule.to) / 60
    parts.minute = minutes(schedule.to) % 60
    return calendar.date(from: parts)
}

func batteryBlocks(limit: Int, percent: Int?, onPower: Bool, ignoreOnPower: Bool) -> Bool {
    guard limit > 0, let percent, percent < limit else { return false }
    return !(onPower && ignoreOnPower)
}

func formatDuration(_ total: Int) -> String {
    var rest = max(0, total)
    var parts: [String] = []
    for (label, size) in [("d", 86400), ("h", 3600), ("m", 60), ("s", 1)] {
        if rest / size > 0 { parts.append("\(rest / size)\(label)") }
        rest %= size
    }
    return parts.isEmpty ? "0s" : parts.joined(separator: " ")
}

func clockLabel(_ date: Date) -> String {
    date.formatted(date: .omitted, time: .shortened)
}

func endLabel(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return clockLabel(date) }
    if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
        return "tomorrow at \(clockLabel(date))"
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE d MMM"
    return "\(formatter.string(from: date)) at \(clockLabel(date))"
}

func describe(_ reason: Reason, now: Date) -> String {
    switch reason {
    case .indefinitely: return "Indefinitely"
    case .duration(let end, _): return "\(formatDuration(Int(end.timeIntervalSince(now).rounded(.up)))) left"
    case .until(let end): return "Until \(endLabel(end, now: now))"
    case .app(let name, _, _): return "While \(name) is running"
    case .schedule(let day, let from, let to, _): return "\(day.capitalized) schedule, \(from) to \(to)"
    }
}
