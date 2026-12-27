import Foundation
import MacDMModels
import Observation

/// One table row: the job plus the latest progress.
struct JobRow: Identifiable, Equatable, Sendable {
    var job: Job
    var progress: JobProgress?
    var activity = JobActivity()

    var id: Job.ID { job.id }
    var isRunning: Bool { job.status == .running }
    var received: Int64 { progress?.received ?? job.receivedBytes }
    var total: Int64? { progress?.total ?? job.totalBytes }
    var speed: Double? { isRunning ? progress?.bytesPerSecond : nil }
    var timeLeft: Duration? { isRunning ? progress?.eta : nil }
    var connections: Int? { isRunning ? progress?.connectionsActive : nil }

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
            case .disk: String(localized: "Waiting for the disk, which is full or can't be written to")
            case .volumeUnavailable:
                Self.volume(job.destinationDirectory).map { String(localized: "Waiting for the disk “\($0)” to be connected") }
                    ?? String(localized: "Waiting for the disk to be connected")
            case .constrainedNetwork: String(localized: "Waiting because this network is in Low Data Mode")
            case .expensiveNetwork: String(localized: "Waiting because this network is a hotspot or mobile connection")
            case .archiveSet: String(localized: "Waiting for the other parts")
            case nil: String(localized: "Waiting")
            }
        case .processing: activity.stage?.label ?? String(localized: "Processing…")
        case .failed: job.lastError?.message
        default: nil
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
