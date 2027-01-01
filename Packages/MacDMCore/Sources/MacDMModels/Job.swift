import Foundation
import os

/// One download: one output file, or one merged video.
public struct Job: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var kind: JobKind
    /// Final file name, no directory.
    public var name: String
    /// True: never rename from server headers.
    public var explicitName: Bool
    /// `[0]` is the primary.
    public var sources: [Source]
    /// Absolute path.
    public var destinationDirectory: String
    /// Set when completed, after any sort or rename.
    public var finalPath: String?
    public var totalBytes: Int64?
    /// Last known; the live value comes from `JobProgress`.
    public var receivedBytes: Int64
    /// Change it with `transition(to:)`, which enforces the transition table.
    public var status: JobStatus
    public var category: Category
    /// True: recompute the category when the name changes.
    public var autoCategory: Bool
    /// Higher runs first.
    public var priority: Int
    /// Manual order within equal priority.
    public var queueIndex: Int
    public var connectionPolicy: ConnectionPolicy
    /// Bytes per second.
    public var speedLimit: Int64?
    public var request: RequestContext
    /// Lowercase hex, 64 characters.
    public var expectedSHA256: String?
    public var verification: VerificationState
    public var origin: JobOrigin
    public var archiveSetID: String?
    /// nil: use the global settings.
    public var postActions: PostActionOverride?
    /// nil for `.http`.
    public var media: MediaSelection?
    /// Only for `.torrent`.
    public var torrent: TorrentState?
    public var createdAt: Date
    public var startedAt: Date?
    public var completedAt: Date?
    public var lastError: JobError?
    public var warnings: [String]
    /// What came of extracting the downloaded archive. nil when it was not to be extracted.
    public var extraction: ExtractionResult?

    public init(
        id: UUID = UUID(), kind: JobKind = .http, name: String, explicitName: Bool = false, sources: [Source],
        destinationDirectory: String, finalPath: String? = nil, totalBytes: Int64? = nil, receivedBytes: Int64 = 0,
        status: JobStatus = .queued, category: Category? = nil, autoCategory: Bool = true, priority: Int = 0,
        queueIndex: Int = 0, connectionPolicy: ConnectionPolicy = .default, speedLimit: Int64? = nil,
        request: RequestContext = RequestContext(), expectedSHA256: String? = nil,
        verification: VerificationState = .none, origin: JobOrigin = .manual, archiveSetID: String? = nil,
        postActions: PostActionOverride? = nil, media: MediaSelection? = nil, torrent: TorrentState? = nil,
        createdAt: Date = Date.now.roundedToMilliseconds, startedAt: Date? = nil, completedAt: Date? = nil,
        lastError: JobError? = nil, warnings: [String] = [], extraction: ExtractionResult? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.explicitName = explicitName
        self.sources = sources
        self.destinationDirectory = destinationDirectory
        self.finalPath = finalPath
        self.totalBytes = totalBytes
        self.receivedBytes = receivedBytes
        self.status = status
        self.category = category ?? .classify(fileName: name)
        self.autoCategory = autoCategory
        self.priority = priority
        self.queueIndex = queueIndex
        self.connectionPolicy = connectionPolicy
        self.speedLimit = speedLimit
        self.request = request
        self.expectedSHA256 = expectedSHA256
        self.verification = verification
        self.origin = origin
        self.archiveSetID = archiveSetID
        self.postActions = postActions
        self.media = media
        self.torrent = torrent
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.lastError = lastError
        self.warnings = warnings
        self.extraction = extraction
    }

    /// Requires `id`, `name`, `sources`, and `destinationDirectory`; everything else has a default.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.value(.kind, or: .http)
        name = try c.decode(String.self, forKey: .name)
        explicitName = try c.value(.explicitName, or: false)
        sources = try c.decode([Source].self, forKey: .sources)
        destinationDirectory = try c.decode(String.self, forKey: .destinationDirectory)
        finalPath = try c.decodeIfPresent(String.self, forKey: .finalPath)
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes)
        receivedBytes = try c.value(.receivedBytes, or: 0)
        // Without a status, do not start anything by surprise.
        status = try c.value(.status, or: .paused)
        category = try c.value(.category, or: .classify(fileName: name))
        autoCategory = try c.value(.autoCategory, or: true)
        priority = try c.value(.priority, or: 0)
        queueIndex = try c.value(.queueIndex, or: 0)
        connectionPolicy = try c.value(.connectionPolicy, or: .default)
        speedLimit = try c.decodeIfPresent(Int64.self, forKey: .speedLimit)
        request = try c.value(.request, or: RequestContext())
        expectedSHA256 = try c.decodeIfPresent(String.self, forKey: .expectedSHA256)
        verification = try c.value(.verification, or: .none)
        origin = try c.value(.origin, or: .manual)
        archiveSetID = try c.decodeIfPresent(String.self, forKey: .archiveSetID)
        postActions = try c.decodeIfPresent(PostActionOverride.self, forKey: .postActions)
        media = try c.decodeIfPresent(MediaSelection.self, forKey: .media)
        torrent = try c.decodeIfPresent(TorrentState.self, forKey: .torrent)
        createdAt = try c.value(.createdAt, or: Date(timeIntervalSince1970: 0))
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        lastError = try c.decodeIfPresent(JobError.self, forKey: .lastError)
        warnings = try c.value(.warnings, or: [])
        extraction = try c.decodeIfPresent(ExtractionResult.self, forKey: .extraction)
    }

    public var primaryURL: URL? { sources.first?.url }
    public var host: String? { primaryURL?.host() }

    /// Moves to `next` if the table in spec/02 section 1 allows it. A forbidden move is a bug: it
    /// traps in debug builds; in release builds it is logged, ignored, and returns false.
    @discardableResult
    public mutating func transition(to next: JobStatus) -> Bool {
        guard status.canTransition(to: next) else {
            let message = "Forbidden status change \(status.rawValue) to \(next.rawValue)"
            Self.log.fault("\(message, privacy: .public)")
            assertionFailure(message)
            return false
        }
        status = next
        return true
    }

    /// Launch-time recovery (spec/02 section 4.2): work that was in flight goes back to the queue.
    /// This is the one place that bypasses the transition table.
    public mutating func recoverAfterLaunch() {
        if status == .running || status == .processing || status == .waiting { status = .queued }
    }

    private static let log = Logger(subsystem: "local.macdm.app", category: "models")
}

public enum JobKind: String, Codable, Sendable, CaseIterable { case http, hls, dash, torrent }

public enum JobStatus: String, Codable, Sendable, CaseIterable {
    /// Eligible to run when a slot is free.
    case queued
    case running
    /// By the owner; never started automatically.
    case paused
    /// Blocked; the reason is runtime state (`WaitReason`).
    case waiting
    /// Post-processing after the bytes are complete.
    case processing
    case completed
    case failed

    public var allowedNext: Set<JobStatus> {
        switch self {
        case .queued: [.running, .paused, .waiting]
        case .waiting: [.queued, .paused]
        case .running: [.paused, .waiting, .processing, .failed, .queued]
        case .processing: [.completed, .failed]
        case .paused: [.queued]
        // `.processing`: "Keep Anyway" after a checksum mismatch (spec/09 section 2).
        case .failed: [.queued, .paused, .processing]
        case .completed: [.queued]
        }
    }

    public func canTransition(to next: JobStatus) -> Bool { allowedNext.contains(next) }
}

/// Why a job is `waiting`. Never persisted.
public enum WaitReason: String, Sendable, CaseIterable {
    case schedule, network
    /// Too little room, or an error, on the destination's disk.
    case disk
    /// Low Data Mode.
    case constrainedNetwork
    case archiveSet
    /// The destination's disk is not connected.
    case volumeUnavailable
    /// A personal hotspot or cellular connection.
    case expensiveNetwork
    /// It failed in a way that may pass, and is tried again by itself (`RetryNote`).
    case retry

    /// Whether "Start Anyway" (`startNow`) can overrule it: these are the owner's own rules. Nothing
    /// starts without a network or a disk.
    public var canBeOverruled: Bool {
        switch self {
        case .schedule, .constrainedNetwork, .expensiveNetwork: true
        case .network, .disk, .volumeUnavailable, .archiveSet, .retry: false
        }
    }
}

// MARK: - Sources and requests

public struct Source: Codable, Sendable, Equatable {
    /// Original URL, user-info stripped.
    public var url: URL
    public var role: SourceRole
    public var state: SourceState

    public init(url: URL, role: SourceRole = .primary, state: SourceState = .unknown) {
        self.url = url
        self.role = role
        self.state = state
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(URL.self, forKey: .url)
        role = try c.value(.role, or: .primary)
        state = try c.value(.state, or: .unknown)
    }
}

public enum SourceRole: String, Codable, Sendable { case primary, mirror }

public enum SourceState: Codable, Sendable, Equatable {
    case unknown, ok, quarantined
    case dead(reason: String)

    private enum CodingKeys: String, CodingKey { case type, reason }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "unknown": self = .unknown
        case "ok": self = .ok
        case "quarantined": self = .quarantined
        case "dead": self = .dead(reason: try c.value(.reason, or: ""))
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unknown: try c.encode("unknown", forKey: .type)
        case .ok: try c.encode("ok", forKey: .type)
        case .quarantined: try c.encode("quarantined", forKey: .type)
        case .dead(let reason):
            try c.encode("dead", forKey: .type)
            try c.encode(reason, forKey: .reason)
        }
    }
}

public struct HTTPHeader: Codable, Sendable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    /// Belongs in the secret store, never in `RequestContext.headers`.
    public var isSecret: Bool { ["cookie", "authorization", "proxy-authorization"].contains(name.lowercased()) }

    /// Set by the engine; a job may not override it (spec/01 section 10).
    public var isReserved: Bool {
        ["range", "if-range", "accept-encoding", "host"].contains(name.lowercased())
    }
}

public struct RequestContext: Codable, Sendable, Equatable {
    public var referer: URL?
    /// nil: the default from settings.
    public var userAgent: String?
    /// Never `Cookie` or `Authorization`.
    public var headers: [HTTPHeader]
    /// The value is in the secret store under the job id.
    public var hasCookie: Bool
    /// The value is in the secret store under the job id.
    public var hasAuthorization: Bool

    public init(referer: URL? = nil, userAgent: String? = nil, headers: [HTTPHeader] = [],
                hasCookie: Bool = false, hasAuthorization: Bool = false) {
        self.referer = referer
        self.userAgent = userAgent
        self.headers = headers
        self.hasCookie = hasCookie
        self.hasAuthorization = hasAuthorization
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        referer = try c.decodeIfPresent(URL.self, forKey: .referer)
        userAgent = try c.decodeIfPresent(String.self, forKey: .userAgent)
        headers = try c.value(.headers, or: [])
        hasCookie = try c.value(.hasCookie, or: false)
        hasAuthorization = try c.value(.hasAuthorization, or: false)
    }
}

/// Secret request values in memory. Not `Codable`, and its description hides the values.
public struct JobSecrets: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Value of the `Cookie` header.
    public var cookie: String?
    /// Value of the `Authorization` header, including its scheme.
    public var authorization: String?

    public init(cookie: String? = nil, authorization: String? = nil) {
        self.cookie = cookie
        self.authorization = authorization
    }

    public static func basic(user: String, password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    public var isEmpty: Bool { cookie == nil && authorization == nil }
    public var description: String {
        "JobSecrets(cookie: \(cookie == nil ? "not set" : "set"), authorization: \(authorization == nil ? "not set" : "set"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

public enum ConnectionPolicy: Codable, Sendable, Equatable {
    case adaptive(max: Int)
    case fixed(Int)

    /// The most connections one download, and all downloads together on one host, may have.
    public static let maximumConnections = 256
    /// The ceiling of an adaptive download unless the owner sets another (`Settings.adaptiveMaximum`).
    public static let usualMaximum = 32
    public static let `default` = ConnectionPolicy.adaptive(max: usualMaximum)

    /// The connection ceiling, always within 1...256 whatever was stored.
    public var maximum: Int {
        switch self {
        case .adaptive(let max): min(Swift.max(max, 1), Self.maximumConnections)
        case .fixed(let count): min(Swift.max(count, 1), Self.maximumConnections)
        }
    }

    private enum CodingKeys: String, CodingKey { case type, max, count }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "adaptive": self = .adaptive(max: try c.value(.max, or: Self.usualMaximum))
        case "fixed": self = .fixed(try c.decode(Int.self, forKey: .count))
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .adaptive(let max):
            try c.encode("adaptive", forKey: .type)
            try c.encode(max, forKey: .max)
        case .fixed(let count):
            try c.encode("fixed", forKey: .type)
            try c.encode(count, forKey: .count)
        }
    }
}

public enum JobOrigin: Codable, Sendable, Equatable {
    case manual, clipboard, dragDrop, urlScheme, service, shortcut
    case browser(name: String)
    case hyperDM(adopted: Bool)
    /// From a browser's own list of downloads. `adopted`: continues the browser's partial file.
    case browserHistory(name: String, adopted: Bool)
    /// From the list of another download manager or torrent app. Files that were complete there are
    /// still that app's too, so nothing happens to them without a command from the owner.
    /// `ownsFiles`: MacDM has since put the files together itself, so they are its own.
    case otherApp(name: String, ownsFiles: Bool = false)
    case feed(id: UUID, itemGUID: String)

    /// Handed over by another program rather than typed by the owner. Such a job never overwrites
    /// an existing file (spec/07 section 3 rule 9).
    public var isCaptured: Bool {
        switch self {
        case .clipboard, .urlScheme, .service, .shortcut, .browser, .browserHistory, .otherApp: true
        case .manual, .dragDrop, .hyperDM, .feed: false
        }
    }

    /// Continues a partial file that another program made.
    public var isAdopted: Bool {
        switch self {
        case .hyperDM(let adopted), .browserHistory(_, let adopted): adopted
        default: false
        }
    }

    /// Added without the owner looking at the address or the name. Such a job never overwrites an
    /// existing file either, and is not sent to a nearer network than its address is on.
    public var isUnattended: Bool {
        if case .feed = self { true } else { false }
    }

    private enum CodingKeys: String, CodingKey { case type, name, adopted, id, itemGUID, ownsFiles }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "manual": self = .manual
        case "clipboard": self = .clipboard
        case "dragDrop": self = .dragDrop
        case "urlScheme": self = .urlScheme
        case "service": self = .service
        case "shortcut": self = .shortcut
        case "browser": self = .browser(name: try c.value(.name, or: ""))
        case "hyperDM": self = .hyperDM(adopted: try c.value(.adopted, or: false))
        case "browserHistory":
            self = .browserHistory(name: try c.value(.name, or: ""), adopted: try c.value(.adopted, or: false))
        case "otherApp": self = .otherApp(name: try c.value(.name, or: ""), ownsFiles: try c.value(.ownsFiles, or: false))
        case "feed": self = .feed(id: try c.decode(UUID.self, forKey: .id), itemGUID: try c.value(.itemGUID, or: ""))
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .manual: try c.encode("manual", forKey: .type)
        case .clipboard: try c.encode("clipboard", forKey: .type)
        case .dragDrop: try c.encode("dragDrop", forKey: .type)
        case .urlScheme: try c.encode("urlScheme", forKey: .type)
        case .service: try c.encode("service", forKey: .type)
        case .shortcut: try c.encode("shortcut", forKey: .type)
        case .browser(let name):
            try c.encode("browser", forKey: .type)
            try c.encode(name, forKey: .name)
        case .hyperDM(let adopted):
            try c.encode("hyperDM", forKey: .type)
            try c.encode(adopted, forKey: .adopted)
        case .browserHistory(let name, let adopted):
            try c.encode("browserHistory", forKey: .type)
            try c.encode(name, forKey: .name)
            try c.encode(adopted, forKey: .adopted)
        case .otherApp(let name, let ownsFiles):
            try c.encode("otherApp", forKey: .type)
            try c.encode(name, forKey: .name)
            if ownsFiles { try c.encode(true, forKey: .ownsFiles) }
        case .feed(let id, let itemGUID):
            try c.encode("feed", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(itemGUID, forKey: .itemGUID)
        }
    }
}

public enum VerificationState: Codable, Sendable, Equatable {
    case none, pending, passed
    /// `actual` is the computed SHA-256, or empty when an archive test failed.
    case failed(actual: String)

    private enum CodingKeys: String, CodingKey { case type, actual }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "none": self = .none
        case "pending": self = .pending
        case "passed": self = .passed
        case "failed": self = .failed(actual: try c.value(.actual, or: ""))
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none: try c.encode("none", forKey: .type)
        case .pending: try c.encode("pending", forKey: .type)
        case .passed: try c.encode("passed", forKey: .type)
        case .failed(let actual):
            try c.encode("failed", forKey: .type)
            try c.encode(actual, forKey: .actual)
        }
    }
}

public struct JobError: Codable, Sendable, Equatable, Error {
    /// Stable machine code, for example `resourceChanged`.
    public var code: String
    /// A sentence for the owner.
    public var message: String
    /// HTTP status, errno, host. Never secrets.
    public var detail: String?
    public var date: Date

    public init(code: String, message: String, detail: String? = nil, date: Date = Date.now.roundedToMilliseconds) {
        self.code = code
        self.message = message
        self.detail = detail
        self.date = date
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.value(.code, or: "unknown")
        message = try c.value(.message, or: "")
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        date = try c.value(.date, or: Date(timeIntervalSince1970: 0))
    }
}

/// Contents of `jobs.json`.
public struct JobsDocument: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var jobs: [Job]

    public init(schemaVersion: Int = currentSchemaVersion, jobs: [Job]) {
        self.schemaVersion = schemaVersion
        self.jobs = jobs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.value(.schemaVersion, or: Self.currentSchemaVersion)
        // Required: a file without it is damaged, not empty.
        jobs = try c.decode([Job].self, forKey: .jobs)
    }
}

/// The outcome of extracting an archive after its download, or on request.
public struct ExtractionResult: Codable, Sendable, Hashable {
    /// The folder the files are in. nil when nothing was extracted.
    public var folder: String?
    /// For the owner: why nothing was extracted, or with a folder, what was left out of it.
    public var problem: String?

    public init(folder: String? = nil, problem: String? = nil) {
        self.folder = folder
        self.problem = problem
    }
}
