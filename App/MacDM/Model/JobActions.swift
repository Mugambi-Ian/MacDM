import Foundation
import MacDMModels

/// What the menus need to know about one selected job. Holds nothing that changes on a progress tick.
struct ActionItem: Equatable, Sendable {
    var id: Job.ID
    var status: JobStatus
    var kind: JobKind
    var category: Category
    var autoCategory: Bool
    var priority: Int
    var finalPath: String?
    var speedLimit: Int64?
    var connectionPolicy: ConnectionPolicy

    init(_ job: Job) {
        id = job.id
        status = job.status
        kind = job.kind
        category = job.category
        autoCategory = job.autoCategory
        priority = job.priority
        finalPath = job.status == .completed ? job.finalPath : nil
        speedLimit = job.speedLimit
        connectionPolicy = job.connectionPolicy
    }
}

/// The commands of the Download menu and the context menu, which are built from the same view.
enum JobAction: CaseIterable, Sendable {
    case open, showInFinder, quickLook
    case resume, pause, startNow, retry
    case getInfo, copyLink, copyPath
    case updateLink, addMirror, speedLimit, connections
    case priority, moveTop, moveBottom
    case category
    case verify, extract
    case downloadAgain, remove, removeAndDelete

    func isEnabled(for items: [ActionItem]) -> Bool {
        guard !items.isEmpty else { return false }
        func any(_ statuses: Set<JobStatus>) -> Bool { items.contains { statuses.contains($0.status) } }
        let single = items.count == 1 ? items[0] : nil
        let unfinished: Set<JobStatus> = [.queued, .running, .paused, .waiting, .failed]
        switch self {
        case .open, .quickLook, .copyPath, .removeAndDelete: return items.contains { $0.finalPath != nil }
        case .showInFinder, .copyLink, .priority, .moveTop, .moveBottom, .category, .remove: return true
        case .resume: return any([.paused, .failed])
        case .pause: return any([.queued, .running, .waiting])
        case .startNow: return any([.queued, .waiting, .paused, .failed])
        case .retry: return any([.failed])
        case .getInfo: return single != nil
        case .updateLink: return single.map { unfinished.contains($0.status) } ?? false
        case .addMirror: return single.map { unfinished.contains($0.status) && $0.kind == .http } ?? false
        case .speedLimit, .connections: return any(unfinished)
        case .verify, .extract: return false  // M3
        case .downloadAgain: return any([.completed, .failed])
        }
    }
}
