import Foundation
import MacDMModels

enum Format {
    static let none = "—"

    static func bytes(_ count: Int64) -> String { ByteCount.text(count) }

    static func speed(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return none }
        return String(localized: "\(bytes(Int64(min(bytesPerSecond, 1e15))))/s")
    }

    static func ratio(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return none }
        return value.formatted(.number.precision(.fractionLength(2)))
    }

    /// Connected of known.
    static func peers(_ torrent: TorrentActivity?) -> String {
        guard let torrent else { return none }
        guard torrent.peersKnown > torrent.peersConnected else { return torrent.peersConnected.formatted() }
        return String(localized: "\(torrent.peersConnected) of \(torrent.peersKnown)")
    }

    static func size(_ row: JobRow) -> String {
        if row.isRunning, let total = row.total {
            return String(localized: "\(bytes(row.received)) of \(bytes(total))")
        }
        return row.total.map(bytes) ?? none
    }

    /// A piece is a power of two, so it is told in binary units: "256 KiB", "4 MiB". So is a part of one.
    static func pieceLength(_ bytes: Int64) -> String {
        let bytes = max(0, bytes)
        guard bytes >= 1_024 else { return String(localized: "\(bytes.formatted()) bytes") }
        var value = Double(bytes) / 1_024, unit = "KiB"
        // Rounded first: 1,023.99 KiB is 1 MiB.
        for next in ["MiB", "GiB"] where (value * 10).rounded() / 10 >= 1_024 { value /= 1_024; unit = next }
        return "\(value.formatted(.number.precision(.fractionLength(0...1)))) \(unit)"
    }

    /// One unit, for a narrow column: "21 min".
    static func compact(_ duration: Duration) -> String {
        let allowed: Set<Duration.UnitsFormatStyle.Unit> = duration < .seconds(60) ? [.seconds] : [.days, .hours, .minutes]
        return duration.formatted(.units(allowed: allowed, width: .abbreviated, maximumUnitCount: 1))
    }

    static func timeLeft(_ duration: Duration?) -> String {
        guard let duration else { return none }
        let allowed: Set<Duration.UnitsFormatStyle.Unit> = duration < .seconds(60) ? [.seconds] : [.days, .hours, .minutes]
        return duration.formatted(.units(allowed: allowed, width: .abbreviated, maximumUnitCount: 2))
    }

    static func percent(_ fraction: Double) -> String {
        // Never shows 100% before the last byte.
        (fraction >= 1 ? 1 : (fraction * 100).rounded(.down) / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    static func priority(_ value: Int) -> String {
        value > 0 ? String(localized: "High") : value < 0 ? String(localized: "Low") : String(localized: "Normal")
    }

    /// Short enough for a narrow column: "now", "10 sec ago", "5 min ago", "3 hr ago", then the date.
    static func added(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 10 else { return String(localized: "now") }
        // The clock moves in steps of ten seconds.
        if seconds < 60 { return String(localized: "\(Int(seconds / 10) * 10) sec ago") }
        if seconds < 3_600 { return String(localized: "\(Int(seconds / 60)) min ago") }
        if seconds < 86_400 { return String(localized: "\(Int(seconds / 3_600)) hr ago") }
        return calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(.dateTime.day().month(.abbreviated)) : date.formatted(date: .numeric, time: .omitted)
    }

    /// In a sentence: "2 minutes ago", "in 3 hours", "now".
    /// For something that has happened: never "in 2 seconds", though the clock of the views is up to
    /// ten seconds behind.
    static func ago(_ date: Date, now: Date) -> String { relative(min(date, now), now: now) }

    static func relative(_ date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: abs(date.timeIntervalSince(now)) < 1 ? now : date, relativeTo: now)
    }
}

/// Speed limits are entered in decimal units (spec/04 section 4).
enum SpeedUnit: Int64, CaseIterable, Sendable {
    case kilobytes = 1_000
    case megabytes = 1_000_000

    var title: String { self == .kilobytes ? "KB/s" : "MB/s" }

    /// nil for empty, unreadable, or non-positive text.
    func bytesPerSecond(_ text: String) -> Int64? {
        let normalised = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalised), value.isFinite, value > 0, value < 1e9 else { return nil }
        return Int64(value * Double(rawValue))
    }
}
