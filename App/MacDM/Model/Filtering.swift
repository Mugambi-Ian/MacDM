import Foundation
import MacDMModels

enum SidebarItem: Hashable, Sendable {
    case all, active, queued, completed, failed
    /// Complete, but the file is no longer where it was saved. In no other list.
    case deleted
    case torrents, seeding, torrentsDownloading, torrentsPaused, torrentsFailed
    case category(Category)
    /// Shows the torrent search instead of downloads.
    case search
    /// Shows the feed's items instead of downloads.
    case feed(Feed.ID)

    static let library: [SidebarItem] = [.all, .active, .queued, .completed, .failed]
    /// The group of its own. Seeding keeps the shortcut it had.
    static let torrentGroup: [SidebarItem] = [.torrents, .seeding, .torrentsDownloading, .torrentsPaused, .torrentsFailed]
    /// In the order of their shortcuts. The newest is last, so that the others keep theirs.
    static let filters = library + torrentGroup + [.deleted]

    func contains(_ job: Job) -> Bool {
        switch self {
        case .all: true
        case .active: job.status == .running || job.status == .processing
        case .queued: job.status == .queued || job.status == .waiting || job.status == .paused
        case .completed: job.status == .completed
        case .failed: job.status == .failed
        case .torrents: job.kind == .torrent
        case .seeding: job.isSeeding
        case .torrentsDownloading: job.kind == .torrent && Self.active.contains(job)
        case .torrentsPaused: job.kind == .torrent && job.status == .paused
        case .torrentsFailed: job.kind == .torrent && job.status == .failed
        case .category(let category): job.category == category
        // Not something a job says of itself: the model looks for the file.
        case .deleted, .search, .feed: false
        }
    }

    /// The table of downloads is on screen.
    var showsDownloads: Bool { self != .search && feedID == nil }

    var feedID: Feed.ID? { if case .feed(let id) = self { id } else { nil } }

    var rawValue: String {
        switch self {
        case .all: "all"
        case .active: "active"
        case .queued: "queued"
        case .completed: "completed"
        case .failed: "failed"
        case .deleted: "deleted"
        case .torrents: "torrents"
        case .seeding: "seeding"
        case .torrentsDownloading: "torrents.downloading"
        case .torrentsPaused: "torrents.paused"
        case .torrentsFailed: "torrents.failed"
        case .category(let category): "category.\(category.rawValue)"
        case .search: "search"
        case .feed(let id): "feed.\(id.uuidString)"
        }
    }

    init?(rawValue: String) {
        if let match = Self.filters.first(where: { $0.rawValue == rawValue }) {
            self = match
        } else if rawValue == "search" {
            self = .search
        } else if rawValue.hasPrefix("category."), let category = Category(rawValue: String(rawValue.dropFirst(9))) {
            self = .category(category)
        } else if rawValue.hasPrefix("feed."), let id = UUID(uuidString: String(rawValue.dropFirst(5))) {
            self = .feed(id)
        } else {
            return nil
        }
    }

    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .active: String(localized: "Active")
        case .queued: String(localized: "Queued")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .deleted: String(localized: "Deleted")
        case .torrents: String(localized: "All Torrents")
        case .seeding: String(localized: "Seeding")
        case .torrentsDownloading: String(localized: "Downloading")
        case .torrentsPaused: String(localized: "Paused")
        case .torrentsFailed: String(localized: "Failed")
        case .category(let category): category.title
        case .search: String(localized: "Search")
        case .feed: String(localized: "Feed")
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .active: "arrow.down.circle"
        case .queued: "clock"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        case .deleted: "trash"
        case .torrents: "point.3.connected.trianglepath.dotted"
        case .seeding: "arrow.up.circle"
        case .torrentsDownloading: "arrow.down.circle"
        case .torrentsPaused: "pause.circle"
        case .torrentsFailed: "exclamationmark.triangle"
        case .category(let category): category.symbol
        case .search: "magnifyingglass"
        case .feed: "dot.radiowaves.up.forward"
        }
    }
}

extension Category {
    var title: String {
        switch self {
        case .video: String(localized: "Video")
        case .music: String(localized: "Music")
        case .documents: String(localized: "Documents")
        case .archives: String(localized: "Archives")
        case .apps: String(localized: "Apps")
        case .images: String(localized: "Images")
        case .other: String(localized: "Other")
        }
    }

    var symbol: String {
        switch self {
        case .video: "film"
        case .music: "music.note"
        case .documents: "doc.text"
        case .archives: "archivebox"
        case .apps: "app.badge"
        case .images: "photo"
        case .other: "questionmark.folder"
        }
    }
}

enum SortColumn: String, CaseIterable, Sendable {
    case name, size, progress, speed, timeLeft, connections, added, category, host, priority
    case seeds, peers, ratio, uploaded, uploadSpeed, downloadLimit, tracker, completedOn, availability, uploadLimit

    /// Changes while a download runs, so the order is refreshed periodically.
    var isVolatile: Bool { Self.volatile.contains(self) }
    private static let volatile: Set<SortColumn> = [
        .size, .progress, .speed, .timeLeft, .connections, .seeds, .peers, .ratio, .uploaded, .uploadSpeed, .availability,
    ]
}

struct TableSort: Equatable, Sendable {
    /// nil: manual queue order.
    var column: SortColumn?
    var ascending = true

    static let queueOrder = TableSort()

    var rawValue: String { column.map { "\($0.rawValue):\(ascending ? "a" : "d")" } ?? "" }

    init(column: SortColumn? = nil, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }

    init(rawValue: String) {
        let parts = rawValue.split(separator: ":")
        column = parts.first.flatMap { SortColumn(rawValue: String($0)) }
        ascending = parts.last != "d"
    }

    /// The order jobs start in (spec/04 section 2 step 4).
    static func startsBefore(_ a: Job, _ b: Job) -> Bool {
        if a.priority != b.priority { return a.priority > b.priority }
        if a.queueIndex != b.queueIndex { return a.queueIndex < b.queueIndex }
        return a.createdAt < b.createdAt
    }

    func areInOrder(_ a: JobRow, _ b: JobRow) -> Bool {
        guard let column else { return Self.startsBefore(a.job, b.job) }
        switch Self.compare(a, b, by: column) {
        case .orderedSame: return Self.startsBefore(a.job, b.job)
        case .orderedAscending: return ascending
        case .orderedDescending: return !ascending
        }
    }

    static func compare(_ a: JobRow, _ b: JobRow, by column: SortColumn) -> ComparisonResult {
        func order<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
            x < y ? .orderedAscending : y < x ? .orderedDescending : .orderedSame
        }
        switch column {
        case .name: return a.job.name.localizedStandardCompare(b.job.name)
        case .size: return order(a.total ?? -1, b.total ?? -1)
        case .progress:
            let byFraction = order(a.fraction ?? -1, b.fraction ?? -1)
            return byFraction == .orderedSame ? order(a.job.status.rawValue, b.job.status.rawValue) : byFraction
        case .speed: return order(a.speed ?? -1, b.speed ?? -1)
        case .timeLeft: return order(a.timeLeft ?? .seconds(Int64.max), b.timeLeft ?? .seconds(Int64.max))
        case .connections: return order(a.connections ?? -1, b.connections ?? -1)
        case .added: return order(a.job.createdAt, b.job.createdAt)
        case .category: return a.job.category.title.localizedStandardCompare(b.job.category.title)
        case .host: return (a.job.host ?? "").localizedStandardCompare(b.job.host ?? "")
        case .priority: return order(a.job.priority, b.job.priority)
        case .seeds: return order(a.torrent?.seedsConnected ?? -1, b.torrent?.seedsConnected ?? -1)
        case .peers: return order(a.torrent?.peersConnected ?? -1, b.torrent?.peersConnected ?? -1)
        case .ratio: return order(a.ratio ?? -1, b.ratio ?? -1)
        case .uploaded: return order(a.uploaded ?? -1, b.uploaded ?? -1)
        case .uploadSpeed: return order(a.uploadSpeed ?? -1, b.uploadSpeed ?? -1)
        case .downloadLimit: return order(a.job.speedLimit ?? .max, b.job.speedLimit ?? .max)
        case .availability: return order(a.availability ?? -1, b.availability ?? -1)
        case .uploadLimit: return order(a.uploadLimit ?? .max, b.uploadLimit ?? .max)
        case .tracker: return (a.trackerHost ?? "").localizedStandardCompare(b.trackerHost ?? "")
        case .completedOn: return order(a.job.completedAt ?? .distantFuture, b.job.completedAt ?? .distantFuture)
        }
    }
}

enum JobSearch {
    /// Case and diacritic insensitive substring of name, host, or URL.
    static func matches(_ job: Job, _ query: String) -> Bool {
        let fields = [job.name, job.host ?? "", job.primaryURL?.absoluteString ?? ""]
        return fields.contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
