import Foundation

// RSS (spec/10 section 1).

public struct Feed: Codable, Sendable, Equatable, Identifiable {
    public static let allowedIntervals = 5...1440

    public var id: UUID
    public var url: URL
    /// From the feed; editable.
    public var title: String
    public var enabled: Bool
    public var intervalMinutes: Int
    /// False: items are listed and the owner picks.
    public var autoDownload: Bool
    /// Case-insensitive substrings or `/regex/`; empty means everything.
    public var include: [String]
    public var exclude: [String]
    public var minimumSize: Int64?
    public var maximumSize: Int64?
    /// nil: the default download folder.
    public var destinationDirectory: String?
    public var subfolderPerFeed: Bool
    /// nil: automatic.
    public var category: Category?
    public var startPaused: Bool
    /// Download automatically only the newest N per refresh.
    public var keepLatest: Int?
    public var etag: String?
    public var lastModified: String?
    public var lastChecked: Date?
    public var lastError: String?

    public init(id: UUID = UUID(), url: URL, title: String = "", enabled: Bool = true, intervalMinutes: Int = 30,
                autoDownload: Bool = false, include: [String] = [], exclude: [String] = [], minimumSize: Int64? = nil,
                maximumSize: Int64? = nil, destinationDirectory: String? = nil, subfolderPerFeed: Bool = true,
                category: Category? = nil, startPaused: Bool = false, keepLatest: Int? = nil, etag: String? = nil,
                lastModified: String? = nil, lastChecked: Date? = nil, lastError: String? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.enabled = enabled
        self.intervalMinutes = intervalMinutes
        self.autoDownload = autoDownload
        self.include = include
        self.exclude = exclude
        self.minimumSize = minimumSize
        self.maximumSize = maximumSize
        self.destinationDirectory = destinationDirectory
        self.subfolderPerFeed = subfolderPerFeed
        self.category = category
        self.startPaused = startPaused
        self.keepLatest = keepLatest
        self.etag = etag
        self.lastModified = lastModified
        self.lastChecked = lastChecked
        self.lastError = lastError
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), url: try c.decode(URL.self, forKey: .url))
        try c.read(&title, .title)
        try c.read(&enabled, .enabled)
        try c.read(&intervalMinutes, .intervalMinutes)
        try c.read(&autoDownload, .autoDownload)
        try c.read(&include, .include)
        try c.read(&exclude, .exclude)
        minimumSize = try c.decodeIfPresent(Int64.self, forKey: .minimumSize)
        maximumSize = try c.decodeIfPresent(Int64.self, forKey: .maximumSize)
        destinationDirectory = try c.decodeIfPresent(String.self, forKey: .destinationDirectory)
        try c.read(&subfolderPerFeed, .subfolderPerFeed)
        category = try c.decodeIfPresent(Category.self, forKey: .category)
        try c.read(&startPaused, .startPaused)
        keepLatest = try c.decodeIfPresent(Int.self, forKey: .keepLatest)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        lastChecked = try c.decodeIfPresent(Date.self, forKey: .lastChecked)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}

public struct FeedItem: Codable, Sendable, Equatable, Identifiable {
    /// guid, else enclosure URL, else link. Unique within one feed only.
    public var id: String
    public var feedID: UUID
    public var title: String
    /// The item's web page; sent as the referrer.
    public var link: URL?
    public var published: Date?
    public var enclosures: [Enclosure]
    public var state: ItemState

    public init(id: String, feedID: UUID, title: String, link: URL? = nil, published: Date? = nil,
                enclosures: [Enclosure] = [], state: ItemState = .new) {
        self.id = id
        self.feedID = feedID
        self.title = title
        self.link = link
        self.published = published
        self.enclosures = enclosures
        self.state = state
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        feedID = try c.decode(UUID.self, forKey: .feedID)
        title = try c.value(.title, or: "")
        link = try c.decodeIfPresent(URL.self, forKey: .link)
        published = try c.decodeIfPresent(Date.self, forKey: .published)
        enclosures = try c.value(.enclosures, or: [])
        // Without a state, never treat an item as new: it could be downloaded twice.
        state = try c.value(.state, or: .seen)
    }
}

public struct Enclosure: Codable, Sendable, Equatable {
    public var url: URL
    public var length: Int64?
    /// MIME type.
    public var type: String?

    public init(url: URL, length: Int64? = nil, type: String? = nil) {
        self.url = url
        self.length = length
        self.type = type
    }
}

public enum ItemState: Codable, Sendable, Equatable {
    case new, seen
    case queued(jobID: Job.ID)
    case skipped(reason: String)

    private enum CodingKeys: String, CodingKey { case type, jobID, reason }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "new": self = .new
        case "seen": self = .seen
        case "queued": self = .queued(jobID: try c.decode(UUID.self, forKey: .jobID))
        case "skipped": self = .skipped(reason: try c.value(.reason, or: ""))
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .new: try c.encode("new", forKey: .type)
        case .seen: try c.encode("seen", forKey: .type)
        case .queued(let jobID):
            try c.encode("queued", forKey: .type)
            try c.encode(jobID, forKey: .jobID)
        case .skipped(let reason):
            try c.encode("skipped", forKey: .type)
            try c.encode(reason, forKey: .reason)
        }
    }
}
