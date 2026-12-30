import Foundation
import Testing
@testable import PrimuseKit

struct SleepTimerPickerTests {
    @Test func restoredTimeSurvivesBothClockChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        for (month, day) in [(3, 10), (11, 3), (6, 15)] {
            let today = try #require(calendar.date(from: DateComponents(year: 2024, month: month, day: day)))
            for minute in [Int.min, 0, 90, 150, 7 * 60, 23 * 60 + 35, .max] {
                let date = SleepTimerSchedulePolicy.pickerDate(minuteOfDay: minute, now: today, calendar: calendar)
                let components = calendar.dateComponents([.hour, .minute], from: date)
                let clock = min(max(0, minute), 1439)
                #expect(components.hour == clock / 60)
                #expect(components.minute == clock % 60)
            }
        }
    }

    @Test func nonexistentPickerTimeDoesNotPostponeThisMorningsAlarmToTomorrow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let today = try #require(calendar.date(from: DateComponents(year: 2024, month: 3, day: 10, hour: 1)))
        let display = SleepTimerSchedulePolicy.pickerDate(minuteOfDay: 150, now: today, calendar: calendar)
        let stop = SleepTimerSchedulePolicy.nextOccurrence(minuteOfDay: 150, after: today, calendar: calendar)
        #expect(stop == SleepTimerSchedulePolicy.nextOccurrence(ofTimeIn: display, after: today, calendar: calendar))
        #expect(calendar.isDate(stop, inSameDayAs: today))
        #expect(calendar.component(.hour, from: stop) == 3)
        #expect(calendar.component(.minute, from: stop) == 0)
    }

    @Test func extremeValuesAreBoundedBeforeIntegerArithmetic() {
        #expect(SleepTimerSchedulePolicy.duration(hours: .max, minutes: .max) == 43_200)
        #expect(SleepTimerSchedulePolicy.duration(hours: .min, minutes: .min) == 60)
        #expect(SleepTimerSchedulePolicy.duration(hours: .min, minutes: 2) == 120)
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let end = SleepTimerSchedulePolicy.extendedEndDate(nil, byMinutes: .max, now: now)
        #expect(end.timeIntervalSince(now) == 43_200)
    }
}
