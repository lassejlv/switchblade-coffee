import Foundation

var failures = 0
func expect(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL \(name)") }
}
func fails(_ name: String, _ body: () throws -> Any) {
    if let value = try? body() { failures += 1; print("FAIL \(name): got \(value)") }
}

let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Copenhagen")!
    return calendar
}()
func at(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 12) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
}
func time(_ text: String, _ now: Date, day: Date? = nil) -> Date? {
    try? parseTime(text, day: day, now: now, calendar: calendar)
}
func days(_ text: String) -> [String]? { try? parseSchedule(text).map(\.day) }

@main struct Tests {
    static func main() {
        expect((try? parseDuration("1h 30m")) == 5400, "1h 30m")
        expect((try? parseDuration("1h30m10s")) == 5410, "1h30m10s")
        expect((try? parseDuration("90 minutes")) == 5400, "90 minutes")
        expect((try? parseDuration("1:30")) == 5400, "1:30")
        expect((try? parseDuration("45")) == 2700, "bare minutes")
        for bad in ["", "0", "0h", "-5m", "soon", "5m later", "99999999h", "1.5h"] { fails("duration \(bad)") { try parseDuration(bad) } }
        expect((try? parseDurationFields(hours: "1", minutes: "", seconds: "5")) == 3605, "fields")
        fails("empty fields") { try parseDurationFields(hours: "", minutes: "", seconds: "") }
        fails("fraction field") { try parseDurationFields(hours: "1.5", minutes: "", seconds: "") }
        fails("huge field") { try parseDurationFields(hours: "9223372036854775807", minutes: "", seconds: "") }

        let noon = at(30, 12)
        expect(time("5pm", noon) == at(30, 17), "5pm")
        expect(time("17:30", noon) == at(30, 17, 30), "17:30")
        expect(time("17.30", noon) == at(30, 17, 30), "17.30")
        expect(time("5", noon) == at(30, 17), "5 means next 5 o'clock")
        expect(time("9am", noon) == at(31, 9), "9am is tomorrow")
        expect(time("09:00", noon) == at(31, 9), "09:00 is tomorrow")
        expect(time("12am", noon) == at(31, 0), "12am")
        expect(time("24:00", noon) == at(31, 0), "24:00")
        expect(time("12pm", at(30, 11)) == noon, "12pm")
        expect(time("9:00", noon, day: at(31, 0)) == at(31, 9), "chosen day")
        expect(time("02:30", at(24, 12, month: 10)) != nil, "clock change")
        expect(time("9:00", noon, day: noon) == nil, "chosen day in the past")
        for bad in ["", "25", "13pm", "0am", "10:60", "24:30", "noon"] { expect(time(bad, noon) == nil, "time \(bad)") }

        expect(days("Schedule for Monday and Thursday from 09:00 to 14:00") == ["monday", "thursday"], "two days")
        expect(days("Schedule for everyday except Tuesday from 13:00 to 20:00")?.count == 6, "except")
        expect(days("Schedule from 10:00 to 16:30")?.count == 7, "all days")
        expect(days("Saturday and Sunday from 20:00 to 23:30") == ["saturday", "sunday"], "weekend days")
        expect(days("weekdays 9:00-17:00")?.count == 5, "weekdays")
        expect(days("mon to fri 9:00-17:00")?.count == 5, "range")
        expect(days("sat-mon 9:00-17:00") == ["monday", "saturday", "sunday"], "range over the week end")
        expect((try? parseSchedule("mondays 9.00 17.30")) == [Schedule(day: "monday", from: "09:00", to: "17:30")], "normalised")
        for bad in ["monday", "monday 9:00", "monday 17:00 to 09:00", "monday 25:00 to 26:00", "except 9:00 to 10:00", "monday 9:00 to 9:00"] {
            fails("schedule \(bad)") { try parseSchedule(bad) }
        }

        expect((try? parseSchedule("mon to fri 9:00-17:00")).map(daysLabel) == "Weekdays", "weekdays label")
        expect((try? parseSchedule("mon, sun 9:00-17:00")).map(daysLabel) == "Monday, Sunday", "days label")

        let work = Schedule(day: "wednesday", from: "09:00", to: "17:00")
        expect(dayName(of: noon, calendar: calendar) == "wednesday", "day name")
        expect(dayName(of: at(27, 12), calendar: calendar) == "sunday", "sunday")
        expect(scheduleEnd(work, now: noon, calendar: calendar) == at(30, 17), "inside")
        expect(scheduleEnd(work, now: at(30, 9), calendar: calendar) != nil, "start included")
        expect(scheduleEnd(work, now: at(30, 17), calendar: calendar) == nil, "end excluded")
        expect(scheduleEnd(work, now: at(31, 12), calendar: calendar) == nil, "other day")

        expect(batteryBlocks(limit: 20, percent: 19, onPower: false, ignoreOnPower: false), "below limit")
        expect(!batteryBlocks(limit: 20, percent: 20, onPower: false, ignoreOnPower: false), "at limit")
        expect(!batteryBlocks(limit: 20, percent: 10, onPower: true, ignoreOnPower: true), "ignored on power")
        expect(!batteryBlocks(limit: 20, percent: nil, onPower: true, ignoreOnPower: false), "no battery")
        expect(formatDuration(5400) == "1h 30m" && formatDuration(0) == "0s", "format")

        print(failures == 0 ? "Core tests passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
