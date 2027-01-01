import Foundation

// BitTorrent and magnet links (spec/13). Implemented by `TorrentClient` (MacDMTorrent).

/// What a torrent job knows about its torrent. nil in jobs of other kinds.
public struct TorrentState: Codable, Sendable, Equatable {
    /// 40 lowercase hex characters. When only the version 2 hash was known at first: its first 20 bytes.
    /// Never changes for a job.
    public var infoHash: String
    /// The original magnet URI, if the job was added that way.
    public var magnet: String?
    /// False while the metadata of a magnet link is being fetched. `files` is empty until then.
    public var metadataComplete: Bool
    public var pieceLength: Int64
    public var pieceCount: Int
    public var isPrivate: Bool
    /// Without padding files.
    public var files: [TorrentFile]
    /// Tiers. The addresses can contain private passkeys: never show or log more than the host.
    public var trackers: [[String]]
    public var webSeeds: [String]
    public var uploadedBytes: Int64
    /// Verified payload.
    public var downloadedBytes: Int64
    public var seeding: SeedingState
    /// nil: the default from settings.
    public var seedPolicy: SeedPolicy?
    /// 64 lowercase hex characters. nil: a version 1 torrent, or not known yet.
    public var infoHashV2: String?
    /// nil until the metadata is known.
    public var metaVersion: TorrentMetaVersion?
    /// 40 lowercase hex characters. nil: a pure version 2 torrent, or not known yet. Differs from
    /// `infoHash` when a hybrid torrent was added by its version 2 hash.
    public var infoHashV1: String?
    public var options: TorrentOptions
    /// Absolute path of the partial or, once complete, final file or folder, as the client knows it.
    /// nil: nothing is on disk yet.
    public var path: String?
    /// The owner changed `trackers`: those in the torrent file are not added again.
    public var hasEditedTrackers: Bool
    /// Those of `trackers` that the owner entered by hand. Only they may be on this Mac or the local
    /// network while the others are not.
    public var ownTrackers: [String]
    // Said by whoever made the torrent. Cleaned and shortened, but untrusted text.
    public var comment: String?
    /// The program it was made with.
    public var creator: String?
    public var creationDate: Date?

    public init(infoHash: String, magnet: String? = nil, metadataComplete: Bool = true, pieceLength: Int64 = 0,
                pieceCount: Int = 0, isPrivate: Bool = false, files: [TorrentFile] = [], trackers: [[String]] = [],
                webSeeds: [String] = [], uploadedBytes: Int64 = 0, downloadedBytes: Int64 = 0,
                seeding: SeedingState = .notStarted, seedPolicy: SeedPolicy? = nil, infoHashV2: String? = nil,
                metaVersion: TorrentMetaVersion? = nil, hasEditedTrackers: Bool = false, ownTrackers: [String] = [], comment: String? = nil,
                creator: String? = nil, creationDate: Date? = nil, infoHashV1: String? = nil,
                options: TorrentOptions = TorrentOptions(), path: String? = nil) {
        self.infoHash = infoHash
        self.magnet = magnet
        self.metadataComplete = metadataComplete
        self.pieceLength = pieceLength
        self.pieceCount = pieceCount
        self.isPrivate = isPrivate
        self.files = files
        self.trackers = trackers
        self.webSeeds = webSeeds
        self.uploadedBytes = uploadedBytes
        self.downloadedBytes = downloadedBytes
        self.seeding = seeding
        self.seedPolicy = seedPolicy
        self.infoHashV2 = infoHashV2
        self.metaVersion = metaVersion
        self.infoHashV1 = infoHashV1
        self.options = options
        self.path = path
        self.hasEditedTrackers = hasEditedTrackers
        self.ownTrackers = ownTrackers
        self.comment = comment
        self.creator = creator
        self.creationDate = creationDate
    }

    /// Requires `infoHash`; everything else has a default.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        infoHash = try c.decode(String.self, forKey: .infoHash)
        magnet = try c.decodeIfPresent(String.self, forKey: .magnet)
        metadataComplete = try c.value(.metadataComplete, or: false)
        pieceLength = try c.value(.pieceLength, or: 0)
        pieceCount = try c.value(.pieceCount, or: 0)
        isPrivate = try c.value(.isPrivate, or: false)
        files = try c.value(.files, or: [])
        trackers = try c.value(.trackers, or: [])
        webSeeds = try c.value(.webSeeds, or: [])
        uploadedBytes = try c.value(.uploadedBytes, or: 0)
        downloadedBytes = try c.value(.downloadedBytes, or: 0)
        seeding = try c.value(.seeding, or: .notStarted)
        seedPolicy = try c.decodeIfPresent(SeedPolicy.self, forKey: .seedPolicy)
        infoHashV2 = try c.decodeIfPresent(String.self, forKey: .infoHashV2)
        metaVersion = try c.decodeIfPresent(TorrentMetaVersion.self, forKey: .metaVersion)
        infoHashV1 = try c.decodeIfPresent(String.self, forKey: .infoHashV1)
        options = try c.value(.options, or: TorrentOptions())
        path = try c.decodeIfPresent(String.self, forKey: .path)
        hasEditedTrackers = try c.value(.hasEditedTrackers, or: false)
        ownTrackers = try c.value(.ownTrackers, or: [])
        comment = try c.decodeIfPresent(String.self, forKey: .comment)
        creator = try c.decodeIfPresent(String.self, forKey: .creator)
        creationDate = try c.decodeIfPresent(Date.self, forKey: .creationDate)
    }

    /// By the largest wanted file: a folder's name says little.
    public func category(named name: String) -> Category {
        let largest = files.filter(\.wanted).max { $0.length < $1.length }
        return .classify(fileName: largest?.path.last ?? name)
    }

    /// Size of the wanted files.
    public var wantedBytes: Int64 {
        files.reduce(0) { sum, file in
            guard file.wanted else { return sum }
            let (total, overflow) = sum.addingReportingOverflow(max(0, file.length))
            return overflow ? .max : total
        }
    }
}

/// Which info-hashes a torrent has (BEP 52).
public enum TorrentMetaVersion: String, Codable, Sendable, CaseIterable {
    case v1, v2
    /// Both.
    case hybrid
}

public struct TorrentFile: Codable, Sendable, Equatable {
    /// Sanitised components, relative to the torrent's folder.
    public var path: [String]
    public var length: Int64
    public var wanted: Bool
    /// -1 low, 0 normal, 1 high.
    public var priority: Int

    public init(path: [String], length: Int64, wanted: Bool = true, priority: Int = 0) {
        self.path = path
        self.length = length
        self.wanted = wanted
        self.priority = priority
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode([String].self, forKey: .path)
        length = try c.decode(Int64.self, forKey: .length)
        wanted = try c.value(.wanted, or: true)
        priority = try c.value(.priority, or: 0)
    }
}

public enum SeedPolicy: Codable, Sendable, Hashable {
    case stopWhenComplete
    /// Uploaded bytes divided by the size of the wanted files.
    case untilRatio(Double)
    /// Minutes spent seeding.
    case untilMinutes(Int)
    case forever

    public static let `default` = SeedPolicy.untilRatio(1.0)

    private enum CodingKeys: String, CodingKey { case type, ratio, minutes }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "stopWhenComplete": self = .stopWhenComplete
        case "untilRatio": self = .untilRatio(try c.decode(Double.self, forKey: .ratio))
        case "untilMinutes": self = .untilMinutes(try c.decode(Int.self, forKey: .minutes))
        case "forever": self = .forever
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .stopWhenComplete: try c.encode("stopWhenComplete", forKey: .type)
        case .untilRatio(let ratio):
            try c.encode("untilRatio", forKey: .type)
            try c.encode(ratio, forKey: .ratio)
        case .untilMinutes(let minutes):
            try c.encode("untilMinutes", forKey: .type)
            try c.encode(minutes, forKey: .minutes)
        case .forever: try c.encode("forever", forKey: .type)
        }
    }
}

public enum SeedingState: Codable, Sendable, Equatable {
    public enum StopReason: String, Codable, Sendable, CaseIterable {
        case policyMet, byOwner, filesMissing
        /// "Check Files" found pieces of a completed torrent that are wrong. The queue has them downloaded again.
        case damaged
    }

    case notStarted
    case active(since: Date)
    case stopped(StopReason)

    private enum CodingKeys: String, CodingKey { case type, since, reason }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "notStarted": self = .notStarted
        case "active": self = .active(since: try c.decode(Date.self, forKey: .since))
        case "stopped": self = .stopped(try c.decode(StopReason.self, forKey: .reason))
        default: throw c.unknownType(.type, type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .notStarted: try c.encode("notStarted", forKey: .type)
        case .active(let since):
            try c.encode("active", forKey: .type)
            try c.encode(since, forKey: .since)
        case .stopped(let reason):
            try c.encode("stopped", forKey: .type)
            try c.encode(reason, forKey: .reason)
        }
    }
}

public enum TorrentInput: Sendable, Equatable {
    /// Contents of a `.torrent` file.
    case file(Data)
    /// A `magnet:` URI.
    case magnet(String)
}

/// What the Add sheet shows, and everything needed to make the job.
public struct TorrentPreview: Sendable, Equatable {
    /// For `Job.name`. The display name of a magnet link until its metadata arrives.
    public var name: String
    /// For `Job.sources[0].url`: the magnet URI, or a `file:` URL of the stored metainfo.
    public var sourceURL: URL
    /// nil for a magnet link.
    public var totalBytes: Int64?
    /// For `Job.torrent`.
    public var state: TorrentState

    public init(name: String, sourceURL: URL, totalBytes: Int64?, state: TorrentState) {
        self.name = name
        self.sourceURL = sourceURL
        self.totalBytes = totalBytes
        self.state = state
    }
}

/// Live numbers for the details popover, polled while it is visible.
public struct TorrentProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case gettingMetadata
        /// "Checking files…", 0...1.
        case checking(Double)
        /// "Moving files…", 0...1.
        case moving(Double)
        case downloading
        case seeding
        case stopping
    }

    public struct FileProgress: Sendable, Equatable {
        /// Verified bytes.
        public var received: Int64
        public var length: Int64
        public init(received: Int64, length: Int64) {
            self.received = received
            self.length = length
        }
    }

    public struct TrackerRow: Sendable, Equatable {
        public enum Status: Sendable, Equatable {
            case notContacted, announcing, working
            case failed(String)
        }
        /// Never the full address.
        public var host: String
        public var tier: Int
        public var status: Status
        /// Time until the next announce.
        public var nextAnnounce: Duration?
        /// Time since the last answer.
        public var lastAnnounce: Duration?
        public var peersReturned: Int
        /// As told by the tracker.
        public var seeds: Int?
        public var leechers: Int?
        /// How often the torrent has been downloaded completely, as told by the tracker.
        public var completed: Int?
        public init(host: String, tier: Int, status: Status, nextAnnounce: Duration?, lastAnnounce: Duration? = nil,
                    peersReturned: Int, seeds: Int? = nil, leechers: Int? = nil, completed: Int? = nil) {
            self.host = host
            self.tier = tier
            self.status = status
            self.nextAnnounce = nextAnnounce
            self.lastAnnounce = lastAnnounce
            self.peersReturned = peersReturned
            self.seeds = seeds
            self.leechers = leechers
            self.completed = completed
        }
    }

    public struct PeerRow: Sendable, Equatable {
        public enum Flag: String, Sendable, CaseIterable {
            case incoming, interested, choking, unchoked, optimistic, snubbed, seed
        }
        public enum Transport: String, Sendable, CaseIterable { case tcp, utp }
        /// How the client learned of the peer.
        public enum Source: String, Sendable, CaseIterable {
            case tracker, magnet, dht, exchange, local, incoming
            /// Known from the last time the torrent ran.
            case resume
        }
        public var address: String
        public var transport: Transport
        /// Obfuscated with RC4. Not a statement about privacy.
        public var isEncrypted: Bool
        /// From the peer id.
        public var client: String
        /// 0...1.
        public var progress: Double
        public var downloadBytesPerSecond: Double
        public var uploadBytesPerSecond: Double
        public var downloadedBytes: Int64
        public var uploadedBytes: Int64
        public var flags: Set<Flag>
        /// nil: not known.
        public var source: Source?
        public init(address: String, transport: Transport = .tcp, client: String, progress: Double,
                    downloadBytesPerSecond: Double, uploadBytesPerSecond: Double, downloadedBytes: Int64 = 0,
                    uploadedBytes: Int64 = 0, flags: Set<Flag>, isEncrypted: Bool = false, source: Source? = nil) {
            self.address = address
            self.transport = transport
            self.client = client
            self.progress = progress
            self.downloadBytesPerSecond = downloadBytesPerSecond
            self.uploadBytesPerSecond = uploadBytesPerSecond
            self.downloadedBytes = downloadedBytes
            self.uploadedBytes = uploadedBytes
            self.flags = flags
            self.isEncrypted = isEncrypted
            self.source = source
        }
    }

    public var jobID: Job.ID
    public var phase: Phase
    public var downloadedBytes: Int64
    public var uploadedBytes: Int64
    public var ratio: Double
    public var downloadBytesPerSecond: Double
    public var uploadBytesPerSecond: Double
    public var peersConnected: Int
    public var seedsConnected: Int
    public var peersKnown: Int
    /// Complete copies among this Mac and the connected peers.
    public var availability: Double
    /// Same order as `TorrentState.files`.
    public var files: [FileProgress]
    public var trackers: [TrackerRow]
    public var peersFromDHT: Int
    public var peersFromExchange: Int
    /// Connected peers that announced themselves on the local network.
    public var peersFromLocalDiscovery: Int
    /// Every connected peer.
    public var peers: [PeerRow]
    /// nil until the metadata is known.
    public var pieces: PieceMap?
    public var webSeeds: [WebSeedRow]

    public init(jobID: Job.ID, phase: Phase, downloadedBytes: Int64 = 0, uploadedBytes: Int64 = 0, ratio: Double = 0,
                downloadBytesPerSecond: Double = 0, uploadBytesPerSecond: Double = 0, peersConnected: Int = 0,
                seedsConnected: Int = 0, peersKnown: Int = 0, availability: Double = 0, files: [FileProgress] = [],
                trackers: [TrackerRow] = [], peersFromDHT: Int = 0, peersFromExchange: Int = 0, peers: [PeerRow] = [],
                peersFromLocalDiscovery: Int = 0, pieces: PieceMap? = nil, webSeeds: [WebSeedRow] = []) {
        self.jobID = jobID
        self.phase = phase
        self.downloadedBytes = downloadedBytes
        self.uploadedBytes = uploadedBytes
        self.ratio = ratio
        self.downloadBytesPerSecond = downloadBytesPerSecond
        self.uploadBytesPerSecond = uploadBytesPerSecond
        self.peersConnected = peersConnected
        self.seedsConnected = seedsConnected
        self.peersKnown = peersKnown
        self.availability = availability
        self.files = files
        self.trackers = trackers
        self.peersFromDHT = peersFromDHT
        self.peersFromExchange = peersFromExchange
        self.peers = peers
        self.peersFromLocalDiscovery = peersFromLocalDiscovery
        self.pieces = pieces
        self.webSeeds = webSeeds
    }
}

/// `Settings.torrentEncryption` (spec/13 section 15.3).
public enum TorrentEncryption: String, Codable, Sendable, CaseIterable {
    /// Tried first; peers that cannot are met without it.
    case prefer
    /// Peers that cannot are not met.
    case require
    case off

    /// Shown next to the setting.
    public static let helpText = "Encryption hides torrent traffic from simple filtering. It does not make downloads anonymous."
}

/// Implemented by `TorrentClient` (MacDMTorrent).
public protocol TorrentDownloading: Sendable {
    /// Throws an `EngineError`. For a file, the metainfo is stored in the data directory.
    func inspect(_ input: TorrentInput) async throws -> TorrentPreview
    /// Downloads, or seeds when `job.status` is `completed`.
    ///
    /// A download ends with `.metadata` (final counters) and then `.finished`, `.failed`, or
    /// `.paused`; `FinishedDownload.partPath` is the final path, already renamed. Seeding goes on
    /// inside the client. Call `start` again with the completed job once post-processing is over, to
    /// tell the client where the files are now and to receive the events of the seeding: `.progress`,
    /// then `.metadata` with the final state when it ends.
    func start(_ job: Job, resume: Bool) -> AsyncStream<JobEvent>
    /// Saves progress and tells the trackers; takes at most about 3 seconds.
    func pause(_ id: Job.ID) async
    func cancel(_ id: Job.ID, deleteFiles: Bool) async
    /// `files` as in `TorrentState.files`, same order. Ignored when nothing is wanted.
    func setFileSelection(_ id: Job.ID, _ files: [TorrentFile]) async
    /// Stops or allows seeding of a running torrent. To seed a job that is not running, call `start`.
    func setSeeding(_ id: Job.ID, active: Bool) async
    /// Verifies every piece again, now or, if the job is not running, at its next start.
    func recheck(_ id: Job.ID) async
    /// Stops "Check Files"; what was known before still counts.
    func cancelRecheck(_ id: Job.ID) async
    func reannounce(_ id: Job.ID) async
    /// Takes effect at once in a torrent that is active. Others get their options from the job.
    func setOptions(_ id: Job.ID, _ options: TorrentOptions) async
    /// Replaces the trackers of a running torrent and returns the list as it is now. Those that were
    /// removed are told goodbye, new ones are asked at once, the others notice nothing. The change comes
    /// back as a `.metadata` event too. Fails with `.notActive` when the torrent is not running.
    @discardableResult
    func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]]
    /// The full addresses by tier, in the order of `TorrentProgress.trackers`. nil when the torrent is not
    /// running. They can contain private passkeys, which is why the snapshot, which may end up in a log,
    /// does not have them: only for changing the list and for "Show Address".
    func trackerAddresses(_ id: Job.ID) async -> [[String]]?
    /// nil when the torrent is not active.
    func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress?

    // The files of a torrent (spec/13 section 20.12). `job` is the job as it is now; it may be active
    // when it seeds, but a download must be paused first. All throw `TorrentFilesError` and have changed
    // nothing then. They return the state to keep; `TorrentState.path` says where the torrent is now.

    /// Moves everything into `directory`, or gives the finished file or folder the name `name`, or both.
    /// Cancelling the task undoes what was done so far.
    func moveFiles(_ job: Job, to directory: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> TorrentState
    /// Call once at launch, before anything is started: ends the moves that a crash has cut short, so that
    /// there is one copy of each torrent. Returns where the files are of those `jobs` that say otherwise.
    func settleMoves(_ jobs: [Job]) async -> [Job.ID: String]
    /// Gives one file inside the torrent another name. Also while it downloads.
    func renameFile(_ job: Job, _ file: Int, to name: String) async throws -> TorrentState
    /// The files were moved by somebody else and are at `path`, or in the folder `path`. They are checked
    /// when the torrent starts next.
    func locateFiles(_ job: Job, at path: String) async throws -> TorrentState
    /// A completed torrent gets other files: it becomes a partial download again, in the same folder.
    func reopen(_ job: Job, files: [TorrentFile]) async throws -> TorrentState
    /// What belongs to the torrent on disk: its folder, or single files when there is more in it.
    func filesOnDisk(_ job: Job) async -> [URL]
    /// The folder `old`, with the torrent somewhere in it, is called `new` now, and `job` says so already.
    /// Only for a torrent that is not active. What is known of its pieces still counts.
    func folderRenamed(_ job: Job, from old: String, to new: String) async

    /// Makes a torrent of files on this Mac (spec/13 section 20.13). Throws a `TorrentCreationError`, or
    /// `CancellationError`.
    func createTorrent(_ recipe: TorrentRecipe, progress: @escaping @Sendable (Double) -> Void) async throws -> CreatedTorrent
    func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary

    /// The owner, a feed or the watch folder has added so many. For the statistics.
    func countAdded(_ torrents: Int) async

    func settingsDidChange() async
    func shutDown() async
    /// Bytes per second; nil means none. Like `Downloading.setLimits`.
    func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async
    /// The network path has changed, or the Mac woke.
    func networkDidChange() async
    /// Saves progress before the Mac sleeps.
    func checkpoint() async
}

extension TorrentDownloading {
    public func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async {}
    public func networkDidChange() async {}
    public func setOptions(_ id: Job.ID, _ options: TorrentOptions) async {}
    public func moveFiles(_ job: Job, to directory: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> TorrentState { throw TorrentFilesError.notAvailable }
    public func settleMoves(_ jobs: [Job]) async -> [Job.ID: String] { [:] }
    public func renameFile(_ job: Job, _ file: Int, to name: String) async throws -> TorrentState { throw TorrentFilesError.notAvailable }
    public func locateFiles(_ job: Job, at path: String) async throws -> TorrentState { throw TorrentFilesError.notAvailable }
    public func reopen(_ job: Job, files: [TorrentFile]) async throws -> TorrentState { throw TorrentFilesError.notAvailable }
    public func filesOnDisk(_ job: Job) async -> [URL] { [] }
    public func folderRenamed(_ job: Job, from old: String, to new: String) async {}
    public func createTorrent(_ recipe: TorrentRecipe, progress: @escaping @Sendable (Double) -> Void) async throws -> CreatedTorrent { throw TorrentFilesError.notAvailable }
    public func countAdded(_ torrents: Int) async {}
    public func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary { throw TorrentFilesError.notAvailable }
    public func checkpoint() async {}
    public func cancelRecheck(_ id: Job.ID) async {}
    public func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]] { throw .notActive }
    public func trackerAddresses(_ id: Job.ID) async -> [[String]]? { nil }
}

/// The stored metainfo and resume files of torrents, by info-hash. Implemented by `FileTorrentStore`
/// (MacDMStore); `TorrentClient` writes the files.
public protocol TorrentFileStoring: Sendable {
    /// Contents of the stored `.torrent` file, or nil.
    func metainfo(_ infoHash: String) -> Data?
    func save(metainfo: Data, _ infoHash: String) throws
    /// The metainfo and the resume file.
    func delete(_ infoHash: String)
    func deleteResume(_ infoHash: String)
    /// Where `.torrent` files are downloaded to. Created when it is missing.
    func fetchDirectory() throws -> URL
}

/// What a torrent is doing, for its row in the list. Runtime state: never saved.
public struct TorrentActivity: Sendable, Equatable {
    public var phase: TorrentProgress.Phase
    /// Complete and allowed to seed, but as many torrents as may seed at once already do.
    public var isQueuedForSeeding: Bool
    public var uploadBytesPerSecond: Double
    public var uploadedBytes: Int64
    public var ratio: Double
    public var peersConnected: Int
    public var seedsConnected: Int
    public var peersKnown: Int
    /// Complete copies among this Mac and the connected peers. nil: not known.
    public var availability: Double?

    public init(phase: TorrentProgress.Phase, isQueuedForSeeding: Bool = false, uploadBytesPerSecond: Double = 0,
                uploadedBytes: Int64 = 0, ratio: Double = 0, peersConnected: Int = 0, seedsConnected: Int = 0,
                peersKnown: Int = 0, availability: Double? = nil) {
        self.phase = phase
        self.availability = availability
        self.isQueuedForSeeding = isQueuedForSeeding
        self.uploadBytesPerSecond = uploadBytesPerSecond
        self.uploadedBytes = uploadedBytes
        self.ratio = ratio
        self.peersConnected = peersConnected
        self.seedsConnected = seedsConnected
        self.peersKnown = peersKnown
    }

    public init(_ progress: TorrentProgress) {
        self.init(phase: progress.phase, uploadBytesPerSecond: progress.uploadBytesPerSecond,
                  uploadedBytes: progress.uploadedBytes, ratio: progress.ratio, peersConnected: progress.peersConnected,
                  seedsConnected: progress.seedsConnected, peersKnown: progress.peersKnown,
                  availability: progress.pieces == nil ? nil : progress.availability)
    }
}

/// Which links and files are torrents (spec/13 section 2).
public enum TorrentLink {
    public static let mimeType = "application/x-bittorrent"
    /// Larger `.torrent` files are not read.
    public static let maximumFileSize: Int64 = 10 * 1024 * 1024

    public static func isMagnet(_ url: URL) -> Bool { url.scheme?.lowercased() == "magnet" }

    public static func isTorrentType(_ type: String?) -> Bool {
        type?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == mimeType
    }

    /// A magnet link, or an address or file whose name or content type says that it is a torrent file.
    public static func isTorrent(_ url: URL, mimeType: String? = nil) -> Bool {
        isMagnet(url) || url.pathExtension.lowercased() == "torrent" || isTorrentType(mimeType)
    }

    /// The contents of a `.torrent` file on this Mac. Throws an `EngineError`.
    public static func read(_ file: URL) throws -> Data {
        let descriptor = open(file.path(percentEncoded: false), O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw EngineError.diskError(errno: errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumFileSize,
              let data = try? handle.read(upToCount: Int(maximumFileSize) + 1), data.count <= maximumFileSize
        else { throw EngineError.invalidTorrent("file size or type") }
        return data
    }

    /// Without its trackers, which can hold private keys.
    public static func plainMagnet(_ torrent: TorrentState) -> URL? { URL(string: torrent.plainMagnet) }
}
