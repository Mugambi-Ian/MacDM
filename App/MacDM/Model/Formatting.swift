import Foundation
import MacDMModels

enum Format {
    static let none = "—"

    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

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

    static func added(_ date: Date) -> String { date.formatted(.relative(presentation: .named)) }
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
