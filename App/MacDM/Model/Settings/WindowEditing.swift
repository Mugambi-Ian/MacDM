import Foundation
import MacDMModels

/// What the schedule and bandwidth editors have in common. The editors work on the model types the
/// queue reads, so there is no second representation to keep in step.
protocol TimeWindow: Identifiable, Equatable, Sendable where ID == UUID {
    var id: UUID { get }
    var enabled: Bool { get set }
    var days: Set<Weekday> { get set }
    var start: TimeOfDay { get set }
    var end: TimeOfDay { get set }
}

extension ScheduleWindow: TimeWindow {}
extension BandwidthWindow: TimeWindow {}

/// Rules about windows, on wall-clock minutes only: no dates, so no time zone or daylight saving.
enum WindowRules {
    static let minutesPerDay = 1_440
    static let minutesPerWeek = 7 * 1_440

    enum Span: Equatable { case sameDay, nextDay, wholeDay }

    static func span(start: TimeOfDay, end: TimeOfDay) -> Span {
        start == end ? .wholeDay : end < start ? .nextDay : .sameDay
    }

    /// The minutes of a week, counted from Monday 00:00, at which the window is in force. A period
    /// that starts on Sunday may reach past the end of the week.
    static func weekRanges(_ window: some TimeWindow) -> [Range<Int>] {
        let from = window.start.minutesSinceMidnight
        var length = window.end.minutesSinceMidnight - from
        if length <= 0 { length += minutesPerDay }
        return Weekday.allCases.enumerated().compactMap { index, day in
            window.days.contains(day) ? (index * minutesPerDay + from)..<(index * minutesPerDay + from + length) : nil
        }
    }

    static func overlap(_ a: some TimeWindow, _ b: some TimeWindow) -> Bool {
        let others = weekRanges(b)
        return weekRanges(a).contains { range in
            others.contains { other in
                [-minutesPerWeek, 0, minutesPerWeek].contains { shift in
                    range.overlaps((other.lowerBound + shift)..<(other.upperBound + shift))
                }
            }
        }
    }

    /// The positions, counted from 1, of the other enabled windows that share time with this one.
    static func overlaps<W: TimeWindow>(of id: UUID, in windows: [W]) -> [Int] {
        guard let window = windows.first(where: { $0.id == id }), window.enabled else { return [] }
        return windows.enumerated().compactMap { index, other in
            other.id != id && other.enabled && overlap(window, other) ? index + 1 : nil
        }
    }

    /// Enabled schedule windows that together allow no time would stop every download for good
    /// (spec/04 section 3 item 2).
    static func allowsNoTime(_ windows: [ScheduleWindow]) -> Bool {
        let enabled = windows.filter(\.enabled)
        return !enabled.isEmpty && enabled.allSatisfy { $0.days.isEmpty }
    }
}

/// A `DatePicker` wants a `Date`. It gets one on a fixed day in UTC, which has no daylight saving,
/// so every one of the 1,440 times exists and comes back unchanged wherever the Mac is.
enum ClockTime {
    static let timeZone = TimeZone.gmt
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }()

    static func date(_ time: TimeOfDay) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(time.minutesSinceMidnight * 60))
    }

    static func time(_ date: Date) -> TimeOfDay {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return TimeOfDay(minutesSinceMidnight: (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }
}

extension AppModel {
    /// Overnight, every day.
    func addScheduleWindow() {
        let window = ScheduleWindow(start: TimeOfDay(minutesSinceMidnight: 23 * 60), end: TimeOfDay(minutesSinceMidnight: 7 * 60))
        updateSettings { $0.scheduleWindows.append(window) }
    }

    /// Working hours, at 1 MB/s.
    func addBandwidthWindow() {
        let window = BandwidthWindow(
            days: [.monday, .tuesday, .wednesday, .thursday, .friday],
            start: TimeOfDay(minutesSinceMidnight: 9 * 60), end: TimeOfDay(minutesSinceMidnight: 17 * 60),
            limit: 1_000_000)
        updateSettings { $0.bandwidthWindows.append(window) }
    }

    func editWindow<W: TimeWindow>(_ list: WritableKeyPath<Settings, [W]> & Sendable, _ id: UUID, _ change: (inout W) -> Void) {
        guard let index = settings[keyPath: list].firstIndex(where: { $0.id == id }) else { return }
        var window = settings[keyPath: list][index]
        change(&window)
        guard window != settings[keyPath: list][index] else { return }
        updateSettings { [window] settings in
            guard let index = settings[keyPath: list].firstIndex(where: { $0.id == id }) else { return }
            settings[keyPath: list][index] = window
        }
    }

    func removeWindow<W: TimeWindow>(_ list: WritableKeyPath<Settings, [W]> & Sendable, _ id: UUID) {
        guard settings[keyPath: list].contains(where: { $0.id == id }) else { return }
        updateSettings { $0[keyPath: list].removeAll { $0.id == id } }
    }

    // MARK: Speed limits

    /// The same switch as the toolbar's tortoise: turning it on with no limit set picks one.
    func setLimitEnabled(_ on: Bool) {
        if on != settings.limitEnabled { toggleLimit() }
    }

    /// nil: no limit. A toggle left on with nothing to apply would say something untrue.
    func setStoredGlobalLimit(_ limit: Int64?) {
        updateSettings {
            $0.globalLimit = limit ?? 0
            if limit == nil { $0.limitEnabled = false }
        }
    }

    func setDefaultJobLimit(_ limit: Int64?) {
        setting(\.defaultJobLimit).wrappedValue = limit ?? 0
    }
}
