import Foundation
import MacDMModels

/// What the schedule and bandwidth windows say at one moment (spec/04 sections 3 and 4).
struct Timetable: Equatable {
    var computedAt: Date
    /// False only outside every enabled schedule window.
    var allowed: Bool
    /// The smallest limit of the bandwidth windows in force; nil outside them.
    var windowLimit: Int64?
    /// The next moment downloads start or stop being allowed.
    var nextChange: ScheduleChange?
    /// The next start or end of any enabled window: when this has to be worked out again.
    var nextBoundary: Date?

    /// Whether it still holds at `date`.
    func covers(_ date: Date) -> Bool {
        date >= computedAt && nextBoundary.map { date < $0 } ?? true
    }

    init(schedule: [ScheduleWindow], bandwidth: [BandwidthWindow], at now: Date, calendar: Calendar) {
        let schedule = schedule.filter(\.enabled)
        let open = schedule.flatMap {
            Self.occurrences(days: $0.days, start: $0.start, end: $0.end, around: now, calendar: calendar)
        }
        let limited = bandwidth.filter { $0.enabled && $0.limit > 0 }.flatMap { window in
            Self.occurrences(days: window.days, start: window.start, end: window.end, around: now, calendar: calendar)
                .map { (interval: $0, limit: window.limit) }
        }
        func isAllowed(_ date: Date) -> Bool {
            schedule.isEmpty || open.contains { $0.contains(date) }
        }
        let scheduleBoundaries = open.flatMap { [$0.lowerBound, $0.upperBound] }.filter { $0 > now }.sorted()
        let allowedNow = isAllowed(now)

        computedAt = now
        allowed = allowedNow
        windowLimit = limited.filter { $0.interval.contains(now) }.map(\.limit).min()
        // A weekly pattern changes within a week if at all; further out only looks like a change
        // because the periods listed run out.
        let horizon = now.addingTimeInterval(7.5 * 86_400)
        nextChange = scheduleBoundaries.first { $0 <= horizon && isAllowed($0) != allowedNow }
            .map { ScheduleChange(date: $0, resumes: !allowedNow) }
        nextBoundary = (scheduleBoundaries + limited.flatMap { [$0.interval.lowerBound, $0.interval.upperBound] })
            .filter { $0 > now }.min()
    }

    /// A window's periods from the one that started yesterday to those of the coming week. `days`
    /// are the days a period starts on.
    static func occurrences(days: Set<Weekday>, start: TimeOfDay, end: TimeOfDay, around now: Date,
                            calendar: Calendar) -> [Range<Date>] {
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Date? {
            calendar.date(byAdding: .day, value: offset, to: today).map { calendar.startOfDay(for: $0) }
        }
        return (-1...8).compactMap { offset -> Range<Date>? in
            guard let first = day(offset),
                  let weekday = Weekday(calendarWeekday: calendar.component(.weekday, from: first)),
                  days.contains(weekday),
                  // `end <= start` crosses midnight; equal times last until the same time next day.
                  let last = end <= start ? day(offset + 1) : first,
                  let from = instant(start, on: first, calendar: calendar),
                  let to = instant(end, on: last, calendar: calendar),
                  from < to
            else { return nil }
            return from..<to
        }
    }

    /// A wall-clock time on the day that begins at `day`. A time skipped by daylight saving becomes
    /// the first instant after the gap; a repeated time means its first occurrence.
    private static func instant(_ time: TimeOfDay, on day: Date, calendar: Calendar) -> Date? {
        calendar.nextDate(after: day.addingTimeInterval(-1),
                          matching: DateComponents(hour: time.hour, minute: time.minute, second: 0),
                          matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
    }
}
