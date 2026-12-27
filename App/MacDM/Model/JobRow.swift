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
    var statusNote: String? {
        switch job.status {
        case .waiting:
            switch activity.waitReason {
            case .schedule: String(localized: "Waiting for schedule")
            case .network: String(localized: "Waiting for network")
            case .disk: String(localized: "Waiting for disk space")
            case .constrainedNetwork: String(localized: "Waiting for an unrestricted network")
            case .archiveSet: String(localized: "Waiting for the other parts")
            case nil: String(localized: "Waiting")
            }
        case .processing: activity.stage?.label ?? String(localized: "Processing…")
        case .failed: job.lastError?.message
        default: nil
        }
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
