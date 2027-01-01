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
    var seeding: Seeding?
    /// The file names of a magnet link have arrived.
    var hasTorrentFiles: Bool
    var isArchive: Bool
    var isChecksumMismatch: Bool
    var options: TorrentOptions?
    var seedPolicy: SeedPolicy?
    var filesProblem: TorrentFilesProblem?

    enum Seeding: Equatable, Sendable { case on, off }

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
        hasTorrentFiles = job.torrent?.metadataComplete ?? false
        seeding = job.torrent.map { torrent in
            job.status == .completed ? (job.isSeeding ? .on : .off) : torrent.seedPolicy == .stopWhenComplete ? .off : .on
        }
        let path = job.status == .completed ? job.finalPath : nil
        isArchive = job.kind == .http && path.map { Category.classify(fileName: ($0 as NSString).lastPathComponent) == .archives } == true
        isChecksumMismatch = job.isChecksumMismatch
        options = job.torrent?.options
        seedPolicy = job.torrent?.seedPolicy
        filesProblem = job.torrentFilesProblem
    }
}

extension Job {
    /// The part file is kept, and "Keep Anyway" can finish it.
    var isChecksumMismatch: Bool { status == .failed && lastError?.code == "checksumMismatch" }
}

/// The commands of the Download menu and the context menu, which are built from the same view.
enum JobAction: CaseIterable, Sendable {
    case open, showInFinder, quickLook
    case resume, pause, startNow, retry
    case getInfo, copyLink, copyPath
    case updateLink, addMirror, speedLimit, connections
    case priority, moveTop, moveBottom
    case category
    case verify, extract, extractTo, keepAnyway
    case startSeeding, stopSeeding, copyMagnet, copyInfoHash, chooseFiles, recheck, reannounce
    case forceStart, torrentOptions, uploadLimit, superSeeding, setLocation, rename, locate, stopFileWork
    case downloadAgain, remove, removeAndDelete

    func isEnabled(for items: [ActionItem]) -> Bool {
        guard !items.isEmpty else { return false }
        func any(_ statuses: Set<JobStatus>) -> Bool { items.contains { statuses.contains($0.status) } }
        let single = items.count == 1 ? items[0] : nil
        let unfinished: Set<JobStatus> = [.queued, .running, .paused, .waiting, .failed]
        switch self {
        case .open, .quickLook, .copyPath: return items.contains { $0.finalPath != nil }
        case .removeAndDelete: return items.contains { $0.finalPath != nil || $0.hasTorrentFiles }
        case .showInFinder, .copyLink, .priority, .moveTop, .moveBottom, .category, .remove: return true
        case .resume: return any([.paused, .failed])
        case .pause: return any([.queued, .running, .waiting])
        case .startNow: return any([.queued, .waiting, .paused, .failed])
        case .retry: return any([.failed])
        case .getInfo: return single != nil
        case .updateLink where single?.kind == .torrent: return false
        case .updateLink: return single.map { unfinished.contains($0.status) } ?? false
        case .addMirror: return single.map { unfinished.contains($0.status) && $0.kind == .http } ?? false
        case .speedLimit: return any(unfinished)
        case .connections: return items.contains { unfinished.contains($0.status) && $0.kind != .torrent }
        case .verify: return single?.finalPath != nil && single?.kind == .http
        case .extract, .extractTo: return items.contains(where: \.isArchive)
        case .keepAnyway: return items.contains(where: \.isChecksumMismatch)
        case .startSeeding: return items.contains { $0.seeding == .off && ($0.status != .completed || $0.finalPath != nil) }
        case .stopSeeding: return items.contains { $0.seeding == .on }
        case .copyMagnet, .copyInfoHash: return items.contains { $0.seeding != nil }
        case .chooseFiles: return single.map { $0.hasTorrentFiles && $0.status != .processing } ?? false
        case .recheck: return items.contains { $0.hasTorrentFiles }
        case .reannounce: return items.contains { $0.seeding != nil && ($0.status == .running || $0.status == .completed && $0.seeding == .on) }
        case .forceStart, .torrentOptions, .uploadLimit: return items.contains { $0.options != nil }
        // Only a torrent that has everything can hide some of it.
        case .superSeeding: return items.contains { $0.status == .completed && $0.seeding == .on }
        // Of any kind. A file that is being put in its place is left alone.
        case .setLocation: return items.contains { $0.status != .processing && $0.filesProblem != .missing }
        case .rename: return single.map { $0.status != .processing && $0.filesProblem != .missing } ?? false
        case .locate: return single?.filesProblem != nil
        case .stopFileWork: return items.contains { $0.hasTorrentFiles }
        case .downloadAgain: return any([.completed, .failed])
        }
    }
}
