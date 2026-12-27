import Foundation
import MacDMModels
import Testing
@testable import MacDM

private func time(_ hour: Int, _ minute: Int = 0) -> TimeOfDay {
    TimeOfDay(minutesSinceMidnight: hour * 60 + minute)
}

private func window(_ days: Set<Weekday>, _ start: Int, _ end: Int, enabled: Bool = true) -> ScheduleWindow {
    ScheduleWindow(enabled: enabled, days: days, start: time(start), end: time(end))
}

@MainActor
struct ScheduleSettingsTests {
    @Test func aWindowCrossesMidnightOrLastsADay() {
        #expect(WindowRules.span(start: time(9), end: time(17)) == .sameDay)
        #expect(WindowRules.span(start: time(23), end: time(7)) == .nextDay)
        #expect(WindowRules.span(start: time(7), end: time(7)) == .wholeDay)
        #expect(WindowRules.weekRanges(window([.monday], 23, 7)) == [1_380..<1_860])
        #expect(WindowRules.weekRanges(window([.tuesday], 6, 6)) == [1_800..<3_240])
        // Past the end of the week.
        #expect(WindowRules.weekRanges(window([.sunday], 23, 7)) == [10_020..<10_500])
    }

    @Test func overlapsAreFoundAcrossMidnightAndTheEndOfTheWeek() {
        #expect(WindowRules.overlap(window([.friday], 23, 7), window([.saturday], 6, 9)))
        #expect(!WindowRules.overlap(window([.friday], 23, 7), window([.saturday], 7, 9)), "touching is not overlapping")
        #expect(!WindowRules.overlap(window([.friday], 23, 7), window([.friday], 6, 9)), "Friday morning is before it")
        #expect(WindowRules.overlap(window([.sunday], 23, 7), window([.monday], 1, 2)))
        #expect(WindowRules.overlap(window([.monday], 1, 2), window([.sunday], 23, 7)))
        #expect(WindowRules.overlap(window([.monday], 12, 12), window([.tuesday], 11, 13)))

        let list = [window([.monday], 9, 17), window([.monday], 16, 18), window([.monday], 10, 11, enabled: false),
                    window([.tuesday], 9, 17)]
        #expect(WindowRules.overlaps(of: list[0].id, in: list) == [2])
        #expect(WindowRules.overlaps(of: list[1].id, in: list) == [1])
        #expect(WindowRules.overlaps(of: list[2].id, in: list).isEmpty)
        #expect(WindowRules.overlaps(of: list[3].id, in: list).isEmpty)
    }

    @Test func onlyEnabledWindowsWithoutDaysStopEverything() {
        #expect(!WindowRules.allowsNoTime([]))
        #expect(WindowRules.allowsNoTime([window([], 1, 2)]))
        #expect(!WindowRules.allowsNoTime([window([], 1, 2, enabled: false)]))
        #expect(!WindowRules.allowsNoTime([window([], 1, 2), window([.monday], 1, 2)]))
    }

    /// Storage is hour and minute; the picker's date is on a day in UTC, which skips nothing.
    @Test func everyMinuteSurvivesThePickerAndStorage() throws {
        for minute in 0..<1_440 {
            let value = TimeOfDay(minutesSinceMidnight: minute)
            #expect(ClockTime.time(ClockTime.date(value)) == value)
        }
        let stored = try MacDMJSON.decoder().decode(
            ScheduleWindow.self, from: MacDMJSON.encoder().encode(window([.sunday, .monday], 2, 3)))
        #expect(stored.start == time(2) && stored.end == time(3) && stored.days == [.monday, .sunday])
        #expect(ClockTime.timeZone.secondsFromGMT() == 0 && ClockTime.timeZone.nextDaylightSavingTimeTransition == nil)
    }

    @Test func editorsWriteTheWindowsTheQueueReads() async {
        let fixture = Fixture()
        let model = fixture.model
        model.addScheduleWindow()
        let id = model.settings.scheduleWindows[0].id
        #expect(model.settings.scheduleWindows[0].start == time(23) && model.settings.scheduleWindows[0].end == time(7))
        #expect(model.settings.scheduleWindows[0].days == Set(Weekday.allCases))
        model.editWindow(\.scheduleWindows, id) { $0.days.remove(.sunday) }
        model.editWindow(\.scheduleWindows, id) { $0.start = time(22, 30) }
        model.editWindow(\.scheduleWindows, id) { $0.enabled = false }
        await fixture.eventuallyStored { $0.scheduleWindows == model.settings.scheduleWindows }
        let saved = model.settings.scheduleWindows[0]
        #expect(!saved.enabled && saved.start == time(22, 30) && saved.days.count == 6)

        model.addBandwidthWindow()
        let limit = model.settings.bandwidthWindows[0].id
        model.editWindow(\.bandwidthWindows, limit) { $0.limit = 250_000 }
        await fixture.eventuallyStored { $0.bandwidthWindows.first?.limit == 250_000 }

        model.removeWindow(\.scheduleWindows, id)
        model.removeWindow(\.bandwidthWindows, limit)
        model.editWindow(\.bandwidthWindows, limit) { $0.limit = 1 }
        #expect(model.settings.scheduleWindows.isEmpty && model.settings.bandwidthWindows.isEmpty)
        await fixture.eventuallyStored { $0.scheduleWindows.isEmpty && $0.bandwidthWindows.isEmpty }
    }

    @Test(arguments: [Int64(1), 999, 1_000, 500_000, 1_000_000, 1_150_000, 1_048_576, 5_000_000, 123_456_789,
                      999_999_999_999])
    func aLimitReadsBackExactly(_ bytes: Int64) {
        #expect(SpeedInput(bytesPerSecond: bytes).result == .limit(bytes))
        for unit in SpeedUnit.allCases {
            #expect(SpeedInput(bytesPerSecond: bytes, unit: unit).result == .limit(bytes))
        }
    }

    @Test func limitsAreParsedInDecimalUnits() {
        var input = SpeedInput(bytesPerSecond: 0)
        #expect(input.result == .none)
        input.text = "1.15"
        input.unit = .megabytes
        #expect(input.result == .limit(1_150_000))
        input.unit = .kilobytes
        #expect(input.result == .limit(1_150))
        for bad in ["0", "-1", "abc", "1e3", "inf", "nan", "1 000", "9999999999999"] {
            input.text = bad
            #expect(input.result == .invalid, "\(bad)")
        }
    }

    @Test func thousandsSeparatorsAreNotTakenForDecimals() {
        let english = Locale(identifier: "en_US"), german = Locale(identifier: "de_DE")
        #expect(DecimalInput.value("1,500", locale: english) == nil)
        #expect(DecimalInput.value("1.125", locale: english) == 1.125)
        #expect(DecimalInput.value("1.500", locale: german) == nil)
        #expect(DecimalInput.value("1,5", locale: german) == 1.5)
    }

    @Test func limitControlsWriteWhatTheQueueReads() async {
        let fixture = Fixture()
        let model = fixture.model
        model.setLimitEnabled(true)
        #expect(model.settings.limitEnabled && model.settings.globalLimit == 1_000_000)
        model.setStoredGlobalLimit(2_000_000)
        model.setDefaultJobLimit(300_000)
        await fixture.eventuallyStored { $0.globalLimit == 2_000_000 && $0.defaultJobLimit == 300_000 && $0.limitEnabled }
        model.setStoredGlobalLimit(nil)
        model.setDefaultJobLimit(nil)
        await fixture.eventuallyStored { $0.globalLimit == 0 && $0.defaultJobLimit == 0 && !$0.limitEnabled }
        model.setStoredGlobalLimit(5_000)
        #expect(!model.settings.limitEnabled, "typing a limit does not switch it on")
    }

    @Test func powerAndNetworkTogglesAreSaved() async {
        let fixture = Fixture()
        let model = fixture.model
        model.setting(\.preventSleepWhileDownloading).wrappedValue = false
        model.setting(\.pauseOnConstrainedNetwork).wrappedValue = false
        model.setting(\.pauseOnExpensiveNetwork).wrappedValue = true
        await fixture.eventuallyStored {
            !$0.preventSleepWhileDownloading && !$0.pauseOnConstrainedNetwork && $0.pauseOnExpensiveNetwork
        }
    }
}
