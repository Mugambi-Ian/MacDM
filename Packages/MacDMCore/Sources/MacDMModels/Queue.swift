import Foundation

public enum QueueEvent: Sendable, Equatable {
    /// Added or changed. The full job, so subscribers never need to ask back.
    case jobChanged(Job)
    case jobRemoved(Job.ID)
    case progress(JobProgress)
    /// Runtime state that is not persisted with the job.
    case activity(Job.ID, JobActivity)
    /// At most 4 per second.
    case summary(QueueSummary)
}

/// Why a job waits, or what it is doing while `processing`. Drives the table's secondary line.
/// The automatic retry a download waits for (spec/04 section 2).
public struct RetryNote: Sendable, Equatable {
    /// Counts from 1.
    public var attempt: Int
    public var limit: Int
    public var date: Date

    public init(attempt: Int, limit: Int, date: Date) {
        (self.attempt, self.limit, self.date) = (attempt, limit, date)
    }
}

public struct JobActivity: Sendable, Equatable {
    public var waitReason: WaitReason?
    /// With `waitReason == .retry`.
    public var retry: RetryNote?
    public var stage: PostStage?
    /// 0...1 within the stage.
    public var stageFraction: Double?
    /// Torrents only: while downloading, and on a completed job while it seeds.
    public var torrent: TorrentActivity?

    public init(waitReason: WaitReason? = nil, stage: PostStage? = nil, stageFraction: Double? = nil,
                torrent: TorrentActivity? = nil, retry: RetryNote? = nil) {
        self.waitReason = waitReason
        self.retry = retry
        self.stage = stage
        self.stageFraction = stageFraction
        self.torrent = torrent
    }
}

public struct QueueSummary: Sendable, Equatable {
    public var running: Int
    public var queued: Int
    public var waiting: Int
    public var totalBytesPerSecond: Double
    /// Received over total, for running jobs with known totals.
    public var aggregateFraction: Double?
    public var effectiveGlobalLimit: Int64?
    public var nextScheduleChange: ScheduleChange?
    /// Torrents that are complete and seeding. They are not part of `running`.
    public var seeding: Int
    /// Of all torrents, downloading or seeding.
    public var uploadBytesPerSecond: Double

    public init(running: Int = 0, queued: Int = 0, waiting: Int = 0, totalBytesPerSecond: Double = 0,
                aggregateFraction: Double? = nil, effectiveGlobalLimit: Int64? = nil, nextScheduleChange: ScheduleChange? = nil,
                seeding: Int = 0, uploadBytesPerSecond: Double = 0) {
        self.running = running
        self.queued = queued
        self.waiting = waiting
        self.totalBytesPerSecond = totalBytesPerSecond
        self.aggregateFraction = aggregateFraction
        self.effectiveGlobalLimit = effectiveGlobalLimit
        self.nextScheduleChange = nextScheduleChange
        self.seeding = seeding
        self.uploadBytesPerSecond = uploadBytesPerSecond
    }
}

public struct ScheduleChange: Sendable, Equatable {
    public var date: Date
    /// True: downloads resume then. False: they pause.
    public var resumes: Bool

    public init(date: Date, resumes: Bool) {
        self.date = date
        self.resumes = resumes
    }
}

// MARK: - Schedule

/// Encoded by name. Days start on Monday, as in the settings editor.
public enum Weekday: String, Codable, Sendable, CaseIterable, Comparable {
    case monday, tuesday, wednesday, thursday, friday, saturday, sunday

    /// `Calendar` numbering: 1 is Sunday.
    public var calendarWeekday: Int { (Self.allCases.firstIndex(of: self)! + 1) % 7 + 1 }

    public init?(calendarWeekday: Int) {
        guard (1...7).contains(calendarWeekday) else { return nil }
        self = Self.allCases[(calendarWeekday + 5) % 7]
    }

    public static func < (a: Weekday, b: Weekday) -> Bool {
        (a.calendarWeekday + 5) % 7 < (b.calendarWeekday + 5) % 7
    }
}

/// Local wall-clock time.
public struct TimeOfDay: Codable, Sendable, Hashable, Comparable {
    /// 0...23.
    public let hour: Int
    /// 0...59.
    public let minute: Int

    /// nil when out of range.
    public init?(hour: Int, minute: Int) {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        self.hour = hour
        self.minute = minute
    }

    /// Any number of minutes, wrapped into one day.
    public init(minutesSinceMidnight minutes: Int) {
        let wrapped = ((minutes % 1440) + 1440) % 1440
        hour = wrapped / 60
        minute = wrapped % 60
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let time = TimeOfDay(hour: try c.decode(Int.self, forKey: .hour), minute: try c.value(.minute, or: 0)) else {
            throw DecodingError.dataCorruptedError(forKey: .hour, in: c, debugDescription: "Time out of range")
        }
        self = time
    }

    public var minutesSinceMidnight: Int { hour * 60 + minute }
    public static func < (a: TimeOfDay, b: TimeOfDay) -> Bool { a.minutesSinceMidnight < b.minutesSinceMidnight }
}

/// When downloads may run.
public struct ScheduleWindow: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var enabled: Bool
    /// The days on which the window starts.
    public var days: Set<Weekday>
    public var start: TimeOfDay
    /// If `end <= start` the window crosses midnight; if equal it lasts 24 hours.
    public var end: TimeOfDay

    public init(id: UUID = UUID(), enabled: Bool = true, days: Set<Weekday> = Set(Weekday.allCases), start: TimeOfDay, end: TimeOfDay) {
        self.id = id
        self.enabled = enabled
        self.days = days
        self.start = start
        self.end = end
    }

    private enum CodingKeys: String, CodingKey { case id, enabled, days, start, end }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        enabled = try c.value(.enabled, or: true)
        days = try c.value(.days, or: Set(Weekday.allCases))
        start = try c.decode(TimeOfDay.self, forKey: .start)
        end = try c.decode(TimeOfDay.self, forKey: .end)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(days.sorted(), forKey: .days)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
    }
}

/// A period with its own speed limit.
public struct BandwidthWindow: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var enabled: Bool
    public var days: Set<Weekday>
    public var start: TimeOfDay
    public var end: TimeOfDay
    /// Bytes per second; must be above 0.
    public var limit: Int64

    public init(id: UUID = UUID(), enabled: Bool = true, days: Set<Weekday> = Set(Weekday.allCases), start: TimeOfDay,
                end: TimeOfDay, limit: Int64) {
        self.id = id
        self.enabled = enabled
        self.days = days
        self.start = start
        self.end = end
        self.limit = limit
    }

    private enum CodingKeys: String, CodingKey { case id, enabled, days, start, end, limit }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        enabled = try c.value(.enabled, or: true)
        days = try c.value(.days, or: Set(Weekday.allCases))
        start = try c.decode(TimeOfDay.self, forKey: .start)
        end = try c.decode(TimeOfDay.self, forKey: .end)
        limit = try c.decode(Int64.self, forKey: .limit)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(days.sorted(), forKey: .days)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encode(limit, forKey: .limit)
    }
}

// MARK: - System conditions

public struct NetworkState: Sendable, Equatable {
    public var satisfied: Bool
    /// Low Data Mode.
    public var constrained: Bool
    /// Personal hotspot or cellular.
    public var expensive: Bool

    public init(satisfied: Bool = true, constrained: Bool = false, expensive: Bool = false) {
        self.satisfied = satisfied
        self.constrained = constrained
        self.expensive = expensive
    }
}

/// System notifications that reach the core through an adapter in the app, because the core
/// does not import AppKit.
public enum SystemEvent: Sendable, Equatable {
    case willSleep, didWake, clockChanged, timeZoneChanged, volumesChanged
}

public protocol SystemConditions: Sendable {
    /// Yields the current state first, then every change.
    func networkUpdates() -> AsyncStream<NetworkState>
    func volumeAvailable(_ path: String) -> Bool
    func freeSpace(_ path: String) -> Int64?
    /// Default: a stream that ends at once.
    func systemEvents() -> AsyncStream<SystemEvent>
}

extension SystemConditions {
    public func systemEvents() -> AsyncStream<SystemEvent> { AsyncStream { $0.finish() } }
}

/// Never blocks anything. For M1, the command-line tool, and tests that do not exercise conditions.
public struct UnrestrictedConditions: SystemConditions {
    public init() {}
    public func networkUpdates() -> AsyncStream<NetworkState> { AsyncStream { $0.yield(NetworkState()) } }
    public func volumeAvailable(_ path: String) -> Bool { true }
    public func freeSpace(_ path: String) -> Int64? { nil }
}
