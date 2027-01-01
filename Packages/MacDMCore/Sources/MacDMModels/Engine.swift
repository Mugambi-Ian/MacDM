import Foundation

// Types shared by the HTTP engine, the media downloader, the queue, and the UI (spec/01).

/// Everything the engine needs to run one job.
public struct JobRequest: Sendable, Equatable {
    public var jobID: Job.ID
    public var name: String
    public var explicitName: Bool
    /// `[0]` is the primary.
    public var sources: [Source]
    public var destinationDirectory: String
    /// Known size, if any. A probe that disagrees while a resume state exists is `.resourceChanged`.
    public var expectedTotal: Int64?
    public var connectionPolicy: ConnectionPolicy
    public var speedLimit: Int64?
    public var request: RequestContext
    /// nil: read the job's secrets from the secret store. Set when probing a draft that has no job yet.
    public var inlineSecrets: JobSecrets?
    /// Redirects, and addresses found in a playlist, may not be nearer than the source they come from
    /// (`URL.isNearer`). Set for jobs that were added without the owner looking.
    public var refusesNearerAddresses: Bool

    public init(jobID: Job.ID = UUID(), name: String = "", explicitName: Bool = false, sources: [Source],
                destinationDirectory: String, expectedTotal: Int64? = nil, connectionPolicy: ConnectionPolicy = .default,
                speedLimit: Int64? = nil, request: RequestContext = RequestContext(), inlineSecrets: JobSecrets? = nil,
                refusesNearerAddresses: Bool = false) {
        self.jobID = jobID
        self.name = name
        self.explicitName = explicitName
        self.sources = sources
        self.destinationDirectory = destinationDirectory
        self.expectedTotal = expectedTotal
        self.connectionPolicy = connectionPolicy
        self.speedLimit = speedLimit
        self.request = request
        self.inlineSecrets = inlineSecrets
        self.refusesNearerAddresses = refusesNearerAddresses
    }

    public init(job: Job) {
        self.init(jobID: job.id, name: job.name, explicitName: job.explicitName, sources: job.sources,
                  destinationDirectory: job.destinationDirectory, expectedTotal: job.totalBytes,
                  connectionPolicy: job.connectionPolicy, speedLimit: job.speedLimit, request: job.request,
                  refusesNearerAddresses: job.origin.isUnattended)
    }
}

/// The part of `Settings` the engine reads.
public struct EngineSettings: Sendable, Equatable {
    public var adaptiveStart: Int
    public var userAgent: String
    /// Seconds.
    public var connectTimeout: Int
    public var readIdleTimeout: Int
    public var stallTimeout: Int
    /// Empty: the system proxy. Never contains a password; that is `SecretKey.proxyPassword`.
    public var proxy: String
    public var proxyBypass: [String]

    public init(_ settings: Settings = Settings()) {
        adaptiveStart = min(max(settings.adaptiveStart, 1), ConnectionPolicy.usualMaximum)
        userAgent = settings.userAgent
        connectTimeout = settings.connectTimeout
        readIdleTimeout = settings.readIdleTimeout
        stallTimeout = settings.stallTimeout
        proxy = settings.proxy
        proxyBypass = settings.proxyBypass
    }
}

// MARK: - Segments and resume state

/// A half-open byte range with the next byte to fetch.
public struct Segment: Codable, Sendable, Equatable {
    /// Inclusive.
    public var start: Int64
    /// Exclusive.
    public var end: Int64
    /// `start <= cursor <= end`.
    public var cursor: Int64
    /// Which source last served it.
    public var sourceIndex: Int

    public init(start: Int64, end: Int64, cursor: Int64? = nil, sourceIndex: Int = 0) {
        self.start = start
        self.end = end
        self.cursor = cursor ?? start
        self.sourceIndex = sourceIndex
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decode(Int64.self, forKey: .start)
        end = try c.decode(Int64.self, forKey: .end)
        cursor = try c.decode(Int64.self, forKey: .cursor)
        sourceIndex = try c.value(.sourceIndex, or: 0)
    }

    public var remaining: Int64 { end - cursor }
    public var received: Int64 { cursor - start }
    public var isComplete: Bool { cursor == end }

    /// Checks the invariants of spec/01 section 4.1 on segments sorted by `start`. `total` nil means
    /// the length is unknown: there must then be exactly one segment, starting at 0.
    /// Safe on untrusted values: compares only, so it cannot overflow.
    public static func validate(_ segments: [Segment], total: Int64?) throws(SegmentError) {
        guard let first = segments.first else {
            if total == 0 { return }
            throw .empty
        }
        guard first.start == 0 else { throw .doesNotStartAtZero }
        for (index, segment) in segments.enumerated() {
            guard segment.start <= segment.cursor, segment.cursor <= segment.end else { throw .cursorOutOfRange(index: index) }
            guard index > 0 else { continue }
            let previousEnd = segments[index - 1].end
            if segment.start > previousEnd { throw .gap(index: index) }
            if segment.start < previousEnd { throw .overlap(index: index) }
        }
        if let total {
            guard segments[segments.count - 1].end == total else { throw .doesNotEndAtTotal }
        } else if segments.count != 1 {
            throw .doesNotEndAtTotal
        }
    }
}

public enum SegmentError: Error, Sendable, Equatable {
    case empty, doesNotStartAtZero, doesNotEndAtTotal
    case gap(index: Int), overlap(index: Int), cursorOutOfRange(index: Int)
}

public struct ResumeState: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version: Int
    public var jobID: UUID
    /// Absolute.
    public var partPath: String
    public var total: Int64?
    public var etag: String?
    public var lastModified: String?
    public var segments: [Segment]
    public var sources: [SourceResume]
    public var adoptedFrom: AdoptionOrigin?
    public var updatedAt: Date

    public init(version: Int = currentVersion, jobID: UUID, partPath: String, total: Int64?, etag: String? = nil,
                lastModified: String? = nil, segments: [Segment], sources: [SourceResume] = [],
                adoptedFrom: AdoptionOrigin? = nil, updatedAt: Date = Date.now.roundedToMilliseconds) {
        self.version = version
        self.jobID = jobID
        self.partPath = partPath
        self.total = total
        self.etag = etag
        self.lastModified = lastModified
        self.segments = segments
        self.sources = sources
        self.adoptedFrom = adoptedFrom
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.value(.version, or: Self.currentVersion)
        jobID = try c.decode(UUID.self, forKey: .jobID)
        partPath = try c.decode(String.self, forKey: .partPath)
        total = try c.decodeIfPresent(Int64.self, forKey: .total)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        segments = try c.decode([Segment].self, forKey: .segments)
        sources = try c.value(.sources, or: [])
        adoptedFrom = try c.decodeIfPresent(AdoptionOrigin.self, forKey: .adoptedFrom)
        updatedAt = try c.value(.updatedAt, or: Date(timeIntervalSince1970: 0))
    }

    /// Meaningful only once `Segment.validate` has passed.
    public var receivedBytes: Int64 { segments.reduce(0) { $0 + $1.received } }
}

public struct SourceResume: Codable, Sendable, Equatable {
    public var originalURL: URL
    /// Last address after redirects.
    public var finalURL: URL?
    /// Validators are per source: they are never compared across hosts.
    public var etag: String?
    public var lastModified: String?
    public var isDead: Bool

    public init(originalURL: URL, finalURL: URL? = nil, etag: String? = nil, lastModified: String? = nil, isDead: Bool = false) {
        self.originalURL = originalURL
        self.finalURL = finalURL
        self.etag = etag
        self.lastModified = lastModified
        self.isDead = isDead
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        originalURL = try c.decode(URL.self, forKey: .originalURL)
        finalURL = try c.decodeIfPresent(URL.self, forKey: .finalURL)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        isDead = try c.value(.isDead, or: false)
    }
}

public enum AdoptionOrigin: Codable, Sendable, Equatable {
    case hyperDM(metaPath: String, adoptedBytes: Int64, date: Date)
    case browser(name: String, adoptedBytes: Int64, date: Date)

    private enum CodingKeys: String, CodingKey { case type, metaPath, name, adoptedBytes, date }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let bytes = try c.decode(Int64.self, forKey: .adoptedBytes)
        let date = try c.decode(Date.self, forKey: .date)
        switch type {
        case "hyperDM": self = .hyperDM(metaPath: try c.decode(String.self, forKey: .metaPath), adoptedBytes: bytes, date: date)
        case "browser": self = .browser(name: try c.decode(String.self, forKey: .name), adoptedBytes: bytes, date: date)
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hyperDM(let metaPath, let adoptedBytes, let date):
            try c.encode("hyperDM", forKey: .type)
            try c.encode(metaPath, forKey: .metaPath)
            try c.encode(adoptedBytes, forKey: .adoptedBytes)
            try c.encode(date, forKey: .date)
        case .browser(let name, let adoptedBytes, let date):
            try c.encode("browser", forKey: .type)
            try c.encode(name, forKey: .name)
            try c.encode(adoptedBytes, forKey: .adoptedBytes)
            try c.encode(date, forKey: .date)
        }
    }
}

/// What the adaptive controller learned about a host (spec/01 section 6.4).
public struct HostProfile: Codable, Sendable, Equatable {
    public var host: String
    /// The fewest connections that were as fast as any number of them: where the next download starts.
    public var bestConnections: Int
    public var sawRefusals: Bool
    /// The connections the host took when it refused more: what the next download does not exceed.
    public var refusedAbove: Int?
    public var lastUsed: Date

    public init(host: String, bestConnections: Int, sawRefusals: Bool = false, refusedAbove: Int? = nil,
                lastUsed: Date = Date.now.roundedToMilliseconds) {
        self.host = host
        self.bestConnections = bestConnections
        self.sawRefusals = sawRefusals
        self.refusedAbove = refusedAbove
        self.lastUsed = lastUsed
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        bestConnections = try c.decode(Int.self, forKey: .bestConnections)
        sawRefusals = try c.value(.sawRefusals, or: false)
        refusedAbove = try c.decodeIfPresent(Int.self, forKey: .refusedAbove)
        lastUsed = try c.value(.lastUsed, or: Date(timeIntervalSince1970: 0))
    }
}

// MARK: - Events

public enum JobEvent: Sendable, Equatable {
    /// Name, size, range support, validators.
    case probed(ProbeResult)
    /// At most 4 per second.
    case progress(JobProgress)
    case sourceChanged(SourceStatus)
    /// Not fatal; shown in the details popover.
    case warning(EngineWarning)
    /// Media jobs only: the pieces are complete and ffmpeg is combining them. The queue shows it as `processing`.
    case merging(fraction: Double?)
    /// If the engine paused by itself, `.warning(.pausing(reason))` comes immediately before this.
    case paused(ResumeState)
    /// Part file complete and fsynced; not yet renamed. The sidecar is still on disk.
    case finished(FinishedDownload)
    case failed(EngineError, ResumeState?)
    /// Torrent jobs only: the file list of a magnet link has arrived, or counters and seeding changed.
    case metadata(TorrentState)
}

public struct ProbeResult: Sendable, Equatable {
    public var sourceIndex: Int
    /// Sanitised.
    public var fileName: String
    public var total: Int64?
    /// Supports range requests, with a known total.
    public var isRanged: Bool
    /// As sent by the server, including a `W/` prefix and quotes.
    public var etag: String?
    public var lastModified: String?
    public var contentType: String?
    /// After redirects.
    public var finalURL: URL
    /// Every hop, in order, without the final URL.
    public var redirects: [URL]

    public init(sourceIndex: Int = 0, fileName: String, total: Int64?, isRanged: Bool, etag: String? = nil,
                lastModified: String? = nil, contentType: String? = nil, finalURL: URL, redirects: [URL] = []) {
        self.sourceIndex = sourceIndex
        self.fileName = fileName
        self.total = total
        self.isRanged = isRanged
        self.etag = etag
        self.lastModified = lastModified
        self.contentType = contentType
        self.finalURL = finalURL
        self.redirects = redirects
    }

    /// Only a strong tag may be used in `If-Range`.
    public var strongETag: String? { etag.flatMap { $0.hasPrefix("W/") ? nil : $0 } }
}

public struct FinishedDownload: Sendable, Equatable {
    public var jobID: Job.ID
    public var partPath: String
    public var bytes: Int64
    public var finalURL: URL?
    public var lastModified: String?
    public var contentType: String?
    public var averageBytesPerSecond: Double
    /// A torrent whose files were there, complete and under their own names, before MacDM did anything.
    public var wasInPlace: Bool

    public init(jobID: Job.ID, partPath: String, bytes: Int64, finalURL: URL? = nil, lastModified: String? = nil,
                contentType: String? = nil, averageBytesPerSecond: Double = 0, wasInPlace: Bool = false) {
        self.jobID = jobID
        self.partPath = partPath
        self.bytes = bytes
        self.finalURL = finalURL
        self.lastModified = lastModified
        self.contentType = contentType
        self.averageBytesPerSecond = averageBytesPerSecond
        self.wasInPlace = wasInPlace
    }
}

public struct JobProgress: Sendable, Equatable {
    public var jobID: UUID
    public var received: Int64
    /// For media jobs, an estimate until every piece size is known.
    public var total: Int64?
    /// Weighted average with a 3 s time constant.
    public var bytesPerSecond: Double
    /// nil if unknown or the speed is 0.
    public var eta: Duration?
    public var connectionsActive: Int
    public var connectionsTarget: Int
    public var resumable: Bool
    /// Byte ranges; for media jobs, pieces.
    public var segments: [SegmentSnapshot]
    public var sources: [SourceStatus]
    public var limiterActive: Bool

    public init(jobID: UUID, received: Int64, total: Int64?, bytesPerSecond: Double = 0, eta: Duration? = nil,
                connectionsActive: Int = 0, connectionsTarget: Int = 0, resumable: Bool = true,
                segments: [SegmentSnapshot] = [], sources: [SourceStatus] = [], limiterActive: Bool = false) {
        self.jobID = jobID
        self.received = received
        self.total = total
        self.bytesPerSecond = bytesPerSecond
        self.eta = eta
        self.connectionsActive = connectionsActive
        self.connectionsTarget = connectionsTarget
        self.resumable = resumable
        self.segments = segments
        self.sources = sources
        self.limiterActive = limiterActive
    }

    /// 0...1, or nil when the total is unknown.
    public var fraction: Double? {
        guard let total else { return nil }
        return total > 0 ? min(1, max(0, Double(received) / Double(total))) : 1
    }
}

public enum SegmentState: String, Sendable { case unassigned, active, backingOff, complete }

public struct SegmentSnapshot: Sendable, Equatable {
    public var start: Int64
    public var end: Int64
    public var cursor: Int64
    public var state: SegmentState
    public var sourceIndex: Int

    public init(start: Int64, end: Int64, cursor: Int64, state: SegmentState, sourceIndex: Int = 0) {
        self.start = start
        self.end = end
        self.cursor = cursor
        self.state = state
        self.sourceIndex = sourceIndex
    }
}

public struct SourceStatus: Sendable, Equatable {
    /// Position in `Job.sources`.
    public var index: Int
    public var host: String
    public var role: SourceRole
    public var state: SourceState
    public var bytes: Int64
    public var bytesPerSecond: Double
    public var connections: Int

    public init(index: Int, host: String, role: SourceRole = .primary, state: SourceState = .unknown, bytes: Int64 = 0,
                bytesPerSecond: Double = 0, connections: Int = 0) {
        self.index = index
        self.host = host
        self.role = role
        self.state = state
        self.bytes = bytes
        self.bytesPerSecond = bytesPerSecond
        self.connections = connections
    }
}

/// Why the engine paused a job without being asked. The queue turns this into `waiting`.
public enum PauseReason: Sendable, Equatable {
    case diskFull(needed: Int64, available: Int64)
    case diskError(errno: Int32)
    case volumeUnavailable
    case networkUnavailable
}

public enum EngineWarning: Sendable, Equatable {
    case notResumable
    case mirrorDropped(host: String, reason: String)
    case sourceQuarantined(host: String)
    /// The server refused connections; `ceiling` is the new maximum.
    case connectionsRefused(host: String, ceiling: Int)
    case linkRefreshed(host: String)
    /// See `JobEvent.paused`.
    case pausing(PauseReason)
    /// Media: tracks or formats skipped, container changed.
    case media(String)

    /// Sentence for the details popover.
    public var message: String {
        switch self {
        case .notResumable: "This server does not support resume."
        case .mirrorDropped(let host, let reason): "The mirror on \(host) is not used: \(reason)."
        case .sourceQuarantined(let host): "\(host) is failing. Trying it again in a minute."
        case .connectionsRefused(let host, let ceiling): "\(host) allows at most \(ceiling) connections."
        case .linkRefreshed(let host): "The link on \(host) was renewed."
        case .pausing(.diskFull): "Paused because the disk is full."
        case .pausing(.diskError(let code)): "Paused because the disk reported error \(code)."
        case .pausing(.volumeUnavailable): "Paused because the destination disk is not available."
        case .pausing(.networkUnavailable): "Paused because there is no network connection."
        case .media(let text): text
        }
    }
}

/// Every way a download can fail, from the engine or the media downloader.
public enum EngineError: Error, Sendable, Equatable {
    // Disk
    case insufficientDiskSpace(needed: Int64, available: Int64)
    case diskError(errno: Int32)
    case permissionDenied(path: String)
    case destinationMissing(path: String)
    // Server
    case resourceChanged
    case protocolViolation(String)
    case httpStatus(Int, host: String)
    case linkExpired(host: String)
    case authenticationRequired(host: String)
    case tooManyRedirects
    case allSourcesDead
    // Connection
    /// `code` is a `URLError.Code` raw value.
    case network(code: Int, host: String)
    case stalled
    // Requests to the engine
    case resumeDataInvalid(String)
    case sourceMismatch
    case invalidURL
    case jobNotFound
    case jobAlreadyRunning
    // Media
    case drmProtected(system: String)
    case liveStreamUnsupported
    case ffmpegMissing
    case mergeFailed(detail: String)
    case manifestChanged
    case manifestInvalid(String)
    // Torrents (spec/13 section 10.5)
    case unsafePath
    case invalidTorrent(String)
    /// The two hash sets of a hybrid torrent disagree.
    case hybridMismatch
    case noPeers
    case metadataTimeout
    case filesMissing
    case portInUse(Int)

    /// Stable code stored in `JobError.code`.
    public var code: String {
        switch self {
        case .insufficientDiskSpace: "insufficientDiskSpace"
        case .diskError: "diskError"
        case .permissionDenied: "permissionDenied"
        case .destinationMissing: "destinationMissing"
        case .resourceChanged: "resourceChanged"
        case .protocolViolation: "protocolViolation"
        case .httpStatus: "httpStatus"
        case .linkExpired: "linkExpired"
        case .authenticationRequired: "authenticationRequired"
        case .tooManyRedirects: "tooManyRedirects"
        case .allSourcesDead: "allSourcesDead"
        case .network: "network"
        case .stalled: "stalled"
        case .resumeDataInvalid: "resumeDataInvalid"
        case .sourceMismatch: "sourceMismatch"
        case .invalidURL: "invalidURL"
        case .jobNotFound: "jobNotFound"
        case .jobAlreadyRunning: "jobAlreadyRunning"
        case .drmProtected: "drmProtected"
        case .liveStreamUnsupported: "liveStreamUnsupported"
        case .ffmpegMissing: "ffmpegMissing"
        case .mergeFailed: "mergeFailed"
        case .manifestChanged: "manifestChanged"
        case .manifestInvalid: "manifestInvalid"
        case .unsafePath: "unsafePath"
        case .invalidTorrent: "invalidTorrent"
        case .hybridMismatch: "hybridMismatch"
        case .noPeers: "noPeers"
        case .metadataTimeout: "metadataTimeout"
        case .filesMissing: "filesMissing"
        case .portInUse: "portInUse"
        }
    }

    /// The detail of the violation that has a message of its own.
    package static let brokenOff = "the server closes the connection before the end of the file"

    /// What an outage or a busy server explains, so that it may pass by itself. The queue tries such
    /// a download again (spec/04 section 2). A certificate that is refused or an address that cannot
    /// be used does not pass.
    public var isTransient: Bool {
        switch self {
        case .stalled, .protocolViolation: true
        case .httpStatus(let status, _): status == 408 || status == 425 || status == 429 || (500...599).contains(status)
        case .network(let code, _): !Self.lastingNetworkCodes.contains(code)
        default: false
        }
    }

    /// `URLError.Code` raw values: a bad or unsupported address, App Transport Security, and what is
    /// wrong with a certificate.
    private static let lastingNetworkCodes: Set<Int> = [-1000, -1002, -1022, -1201, -1202, -1203, -1204, -1205, -1206]

    /// Wording from spec/05 section 13 and spec/08 section 7.
    public func message(volumeName: String? = nil) -> String {
        switch self {
        case .insufficientDiskSpace(let needed, let available):
            "Not enough space\(volumeName.map { " on \"\($0)\"" } ?? ""). "
                + "\(ByteCount.text(needed)) needed, \(ByteCount.text(available)) available."
        case .diskError: "The disk reported an error while saving the file."
        case .permissionDenied: "MacDM is not allowed to save in this folder. Choose another folder."
        case .destinationMissing: "The destination folder no longer exists. Choose another folder."
        case .resourceChanged: "The file on the server changed. Download it again from the beginning?"
        case .protocolViolation(Self.brokenOff): "The server keeps closing the connection before the file is complete."
        case .protocolViolation: "The server sent an invalid response."
        case .httpStatus(let status, _): "The server answered with error \(status)."
        case .linkExpired: "This link has expired. Get a new link from the website and choose Update Link."
        case .authenticationRequired: "The server needs a user name and password."
        case .tooManyRedirects: "The link redirects too many times."
        case .allSourcesDead: "None of the links for this download work any more."
        case .network: "The connection to the server failed."
        case .stalled: "No data received for 2 minutes."
        case .resumeDataInvalid: "The saved progress can't be used. Download the file again from the beginning?"
        case .sourceMismatch: "The new link points to a different file (size or version does not match)."
        case .invalidURL: "This is not a valid web link."
        case .jobNotFound: "This download is no longer in the list."
        case .jobAlreadyRunning: "This download is already running."
        case .drmProtected(let system): "This video is copy-protected (\(system)) and can't be downloaded."
        case .liveStreamUnsupported: "Live streams can't be downloaded. Try again after the broadcast has ended."
        case .ffmpegMissing: "ffmpeg is needed to save streaming video."
        case .mergeFailed: "The video pieces were downloaded but could not be combined."
        case .manifestChanged: "The stream changed while downloading. Download it again from the beginning?"
        case .manifestInvalid: "This video stream could not be read."
        case .unsafePath: "This torrent contains file names MacDM can't save safely."
        case .invalidTorrent: "This torrent file is damaged or not a torrent."
        case .hybridMismatch: "This torrent contradicts itself and may be malicious. Its files can't be trusted."
        case .noPeers: "No one sharing this torrent could be reached."
        case .metadataTimeout: "Couldn't get this torrent's information from other peers."
        case .filesMissing: "The downloaded files were moved or deleted."
        case .portInUse(let port): "Port \(String(port)) is in use. Incoming connections are off."
        }
    }

    /// Technical detail without secrets.
    public var detail: String? {
        switch self {
        case .diskError(let code): "errno \(code)"
        case .permissionDenied(let path), .destinationMissing(let path): path
        case .protocolViolation(let text), .resumeDataInvalid(let text), .manifestInvalid(let text),
             .invalidTorrent(let text): text
        case .httpStatus(let status, let host): "HTTP \(status) from \(host)"
        case .linkExpired(let host), .authenticationRequired(let host): host
        case .network(let code, let host): "Network error \(code) from \(host)"
        case .mergeFailed(let detail): detail
        default: nil
        }
    }

    public func jobError(volumeName: String? = nil, date: Date = Date.now.roundedToMilliseconds) -> JobError {
        JobError(code: code, message: message(volumeName: volumeName), detail: detail, date: date)
    }
}
