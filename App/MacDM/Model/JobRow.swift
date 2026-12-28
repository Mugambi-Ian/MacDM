import Foundation
import MacDMModels
import Observation

extension Job {
    /// A complete torrent that is uploading, or will as soon as the client has started.
    var isSeeding: Bool {
        guard status == .completed, finalPath != nil, let torrent else { return false }
        if case .stopped = torrent.seeding { return false }
        return true
    }

    /// The magnet link that the torrent was added with, or one made from what is known. A private
    /// torrent's trackers are left out: their addresses can be the owner's own.
    var magnetLink: String? {
        guard let torrent else { return nil }
        if let magnet = torrent.magnet { return magnet }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        func field(_ name: String, _ value: String) -> String {
            "&\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }
        let trackers = torrent.isPrivate ? [] : Array(torrent.trackers.joined())
        return torrent.plainMagnet + field("dn", name) + trackers.map { field("tr", $0) }.joined()
    }
}

/// One table row: the job plus the latest progress.
struct JobRow: Identifiable, Equatable, Sendable {
    var job: Job
    var progress: JobProgress?
    var activity = JobActivity()
    /// Complete, but the file is no longer where it was saved.
    var isDeleted = false
    /// What "Extract" is doing, while it runs. The download itself stays completed.
    var unpacking: Unpacking?

    var id: Job.ID { job.id }
    var isRunning: Bool { job.status == .running }
    var received: Int64 { progress?.received ?? job.receivedBytes }
    var total: Int64? { progress?.total ?? job.totalBytes }
    var speed: Double? { isRunning ? progress?.bytesPerSecond : nil }
    var timeLeft: Duration? { isRunning ? progress?.eta : nil }
    /// For the row's own cells: an archive that is being unpacked has a speed and an end as a
    /// download has. The totals of the window count downloads alone.
    var shownSpeed: Double? { isExtracting ? unpacking?.bytesPerSecond : speed }
    var shownTimeLeft: Duration? { isExtracting ? unpacking?.timeLeft : timeLeft }
    /// The time left of an extraction is that of the step it is on, and says which: "12 min (1/2)".
    var shownTimeLeftText: String {
        guard isExtracting, let unpacking, let left = unpacking.timeLeft else { return Format.timeLeft(shownTimeLeft) }
        return "\(Format.timeLeft(left)) \(unpacking.stepText)"
    }
    /// "Verifying (1/2)", then "Extracting (2/2)". nil when no archive is being extracted.
    var extractionStepTitle: String? {
        guard isExtracting, let unpacking else { return nil }
        return unpacking.isChecking
            ? String(localized: "Verifying \(unpacking.stepText)") : String(localized: "Extracting \(unpacking.stepText)")
    }
    var connections: Int? { isRunning ? progress?.connectionsActive : nil }

    var torrent: TorrentActivity? { activity.torrent }
    /// Of the first tracker. Only the host: an address can hold a passkey.
    var trackerHost: String? { job.torrent?.trackers.lazy.compactMap(\.first).first.map(TrackerValue.host) }
    var availability: Double? { torrent?.availability }
    var uploadLimit: Int64? { job.torrent?.options.uploadLimit }
    var uploadSpeed: Double? { torrent?.uploadBytesPerSecond }
    var uploaded: Int64? { job.torrent.map { torrent?.uploadedBytes ?? $0.uploadedBytes } }
    var ratio: Double? {
        guard let state = job.torrent else { return nil }
        if let torrent { return torrent.ratio }
        let size = state.wantedBytes
        return size > 0 ? Double(state.uploadedBytes) / Double(size) : nil
    }

    var fraction: Double? {
        if job.status == .completed { return 1 }
        guard let total else { return nil }
        return total > 0 ? min(1, max(0, Double(received) / Double(total))) : 1
    }

    /// The grey or red second line, only when there is something to say.
    var statusNote: String? { statusNote(resumesAt: nil) }

    /// `resumesAt`: when the schedule next allows downloads.
    func statusNote(resumesAt: Date?) -> String? {
        switch job.status {
        case .waiting:
            switch activity.waitReason {
            case .schedule:
                resumesAt.map { String(localized: "Waiting for the schedule, which starts \(Self.time($0))") }
                    ?? String(localized: "Waiting for the schedule")
            case .network: String(localized: "Waiting for a network connection")
            case .retry:
                [job.lastError?.message, activity.retry.map {
                    String(localized: "Trying again at \(Self.time($0.date)), attempt \($0.attempt) of \($0.limit).")
                } ?? String(localized: "Trying again soon.")].compactMap(\.self).joined(separator: " ")
            case .disk: String(localized: "Waiting for the disk, which is full or can’t be written to")
            case .volumeUnavailable:
                Self.volume(job.destinationDirectory).map { String(localized: "Waiting for the disk “\($0)” to be connected") }
                    ?? String(localized: "Waiting for the disk to be connected")
            case .constrainedNetwork: String(localized: "Waiting because this network is in Low Data Mode")
            case .expensiveNetwork: String(localized: "Waiting because this network is a hotspot or mobile connection")
            case .archiveSet: String(localized: "Waiting for the other parts")
            case nil: String(localized: "Waiting")
            }
        case .processing: activity.stage?.label ?? String(localized: "Processing…")
        case .failed: movingNote ?? job.torrentFilesProblem?.message ?? job.lastError?.message
        case .completed where isDeleted: String(localized: "The file was moved or deleted")
        case .completed where isExtracting: extractionStepTitle
        case .completed: movingNote ?? job.torrentFilesProblem?.message ?? extractionNote ?? torrentNote
        case .running: torrentNote
        case .queued, .paused: movingNote
        }
    }

    private var extractionNote: String? {
        guard let result = job.extraction else { return nil }
        guard let folder = result.folder else { return result.problem }
        let place = String(localized: "Extracted to “\((folder as NSString).lastPathComponent)”")
        return result.problem.map { "\(place). \($0)" } ?? place
    }

    private static func share(_ fraction: Double) -> Double { fraction.isFinite ? min(max(fraction, 0), 1) : 0 }

    private var movingNote: String? { if case .moving = torrent?.phase { torrentNote } else { nil } }

    /// The files are being moved or checked, which can be stopped.
    var isWorkingOnFiles: Bool { fileWork != nil }

    var isExtracting: Bool { unpacking != nil && job.status == .completed }
    /// The archive is read through before anything is unpacked. That has a bar of its own.
    var isChecking: Bool { isExtracting && unpacking?.isChecking == true }

    /// For the Progress column: "Moving 35%".
    var fileWorkText: String? {
        switch torrent?.phase {
        case .moving(let fraction): String(localized: "Moving \(Format.percent(Self.share(fraction)))")
        case .checking(let fraction): String(localized: "Checking \(Format.percent(Self.share(fraction)))")
        default: nil
        }
    }

    var fileWork: (title: String, fraction: Double)? {
        switch torrent?.phase {
        case .moving(let fraction): (String(localized: "Moving files…"), Self.share(fraction))
        case .checking(let fraction): (String(localized: "Checking files…"), Self.share(fraction))
        default: nil
        }
    }

    private var torrentNote: String? {
        guard let torrent else { return nil }
        switch torrent.phase {
        case .gettingMetadata: return String(localized: "Getting torrent information…")
        case .checking(let fraction): return String(localized: "Checking files… \(Format.percent(Self.share(fraction)))")
        case .moving(let fraction): return String(localized: "Moving files… \(Format.percent(Self.share(fraction)))")
        case .stopping: return String(localized: "Stopping…")
        case .downloading: return torrent.peersConnected == 0 ? String(localized: "No peers") : nil
        case .seeding:
            if torrent.isQueuedForSeeding { return String(localized: "Queued for seeding") }
            return String(localized: "Seeding — ratio \(Format.ratio(torrent.ratio))")
        }
    }

    /// Whether "Start Anyway" would start it: the owner's own rules hold it back, nothing else.
    var canStartAnyway: Bool { job.status == .waiting && activity.waitReason?.canBeOverruled == true }

    private static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.wide).hour().minute())
    }

    /// The name of the disk a folder is on, unless that is the startup disk.
    static func volume(_ directory: String) -> String? {
        let parts = URL(filePath: directory).pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? parts[2] : nil
    }

    var isError: Bool { job.status == .failed }
    /// Complete, but the archive was not extracted, or not all of it.
    /// Not while it is being tried again: what went wrong last time is about to be replaced.
    var hasExtractionProblem: Bool { job.status == .completed && job.extraction?.problem != nil && !isExtracting }
    var wasNotExtracted: Bool { hasExtractionProblem && job.extraction?.folder == nil }
}

/// "Extract" on an archive: first it is checked, then unpacked. Each has a bar of its own, from
/// nothing to the end, with a time left; the unpacking has a speed too, as a download has.
struct Unpacking: Equatable, Sendable {
    /// The archive is being read through; nothing is written yet.
    var isChecking = true
    /// nil until the tool has said how far it is.
    var fraction: Double?
    /// What is unpacked in all, when the archive says.
    var bytes: Int64?
    var bytesPerSecond: Double?
    var timeLeft: Duration?
    /// When each of the last steps was reached: the speed is that of the last minutes, not of the
    /// whole, so that it follows a disk that slows down.
    private var steps: [(at: ContinuousClock.Instant, fraction: Double)] = []

    static func == (a: Unpacking, b: Unpacking) -> Bool {
        a.isChecking == b.isChecking && a.fraction == b.fraction && a.bytes == b.bytes
            && a.bytesPerSecond == b.bytesPerSecond && a.timeLeft == b.timeLeft
    }

    /// Which of the two steps this is: "(1/2)" while every file of the archive is verified, "(2/2)"
    /// while they are written.
    var stepText: String { "(\(isChecking ? 1 : 2)/2)" }

    /// Checking begins. Until the tool says how far it is, the bar only moves.
    mutating func check(at now: ContinuousClock.Instant) {
        isChecking = true
        start(at: now)
        fraction = nil
    }

    /// Unpacking begins, at nothing.
    mutating func begin(at now: ContinuousClock.Instant) {
        isChecking = false
        start(at: now)
    }

    private mutating func start(at now: ContinuousClock.Instant) {
        fraction = 0
        bytesPerSecond = nil
        timeLeft = nil
        steps = [(now, 0)]
    }

    /// A whole percent at a time: the table is not drawn again for less. Returns whether anything
    /// that is shown changed.
    mutating func reach(_ value: Double, at now: ContinuousClock.Instant) -> Bool {
        let shown = (min(max(value, 0), 1) * 100).rounded(.down) / 100
        guard shown != fraction else { return false }
        if steps.isEmpty { steps = [(now, fraction ?? 0)] }
        fraction = shown
        steps.append((now, shown))
        if steps.count > Self.window { steps.removeFirst(steps.count - Self.window) }
        guard let first = steps.first, shown > first.fraction else { return true }
        let seconds = Double((now - first.at).components.seconds) + Double((now - first.at).components.attoseconds) / 1e18
        guard seconds > 0 else { return true }
        let rate = (shown - first.fraction) / seconds
        bytesPerSecond = bytes.map { Double($0) * rate }
        let left = ((1 - shown) / rate).rounded(.up)
        timeLeft = left < 365 * 86_400 ? .seconds(Int64(left)) : nil
        return true
    }

    private static let window = 12
}

/// Lets a progress tick redraw one row's cells without rebuilding the whole table.
@Observable @MainActor
final class RowBox: Identifiable {
    nonisolated let id: Job.ID
    var row: JobRow

    init(_ row: JobRow) {
        id = row.id
        self.row = row
    }
}

extension Sequence where Element == JobRow {
    /// How long until all of them are done at the speed they have together: what is left of those
    /// that run or are queued, over the speed of those that run. Paused, waiting and failed ones do
    /// not count: they do not go on by themselves. A queued one whose size is not known yet is left
    /// out. nil while nothing runs, nothing arrives, or the size of one that runs is not known.
    var timeLeftTogether: Duration? {
        var left: Int64 = 0
        var speed = 0.0
        var runs = false
        for row in self {
            switch row.job.status {
            case .running:
                guard let total = row.total else { return nil }
                runs = true
                speed += row.speed ?? 0
                left += Swift.max(0, total - row.received)
            case .queued:
                if let total = row.total { left += Swift.max(0, total - row.received) }
            case .paused, .waiting, .processing, .completed, .failed:
                continue
            }
        }
        guard runs, left > 0, speed >= 1 else { return nil }
        let seconds = (Double(left) / speed).rounded(.up)
        // More than a year says nothing.
        return seconds < 365 * 86_400 ? .seconds(Int64(seconds)) : nil
    }
}
