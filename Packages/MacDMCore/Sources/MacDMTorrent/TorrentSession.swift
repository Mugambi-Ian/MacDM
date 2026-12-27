import Foundation
import MacDMModels

/// What sessions share. Made once by `TorrentClient`.
struct TorrentServices: Sendable {
    let time: TimeSource
    let files: TorrentFiles
    let budget: ConnectionBudget
    let dialer: PeerDialer
    let tracker: any TrackerAnnouncing
    /// Opens the listener if needed.
    let preparePort: @Sendable () async -> PortStatus
    let port: @Sendable () -> PortStatus
    let isPathInUse: @Sendable (_ path: String, _ job: Job.ID) -> Bool
    let extensions: [@Sendable () -> any PeerExtension]
    let metadataFetcher: (@Sendable () -> any MetadataFetching)?
    let peerSources: [any PeerSourcing]
    let external: ExternalAddresses
    /// Our address on the IPv6 internet, for trackers.
    let ipv6: @Sendable () -> PeerAddress?
    /// nil: web seeds are not used.
    let webSeeds: (any WebSeedFetching)?
    /// See `NetworkPolicy.judgesPeers`.
    let judgesPeers: @Sendable () -> Bool
    let allowsWebSeed: @Sendable (_ host: String) -> Bool
    let refusesNearby: Bool
    /// The torrent turned out to have these hashes. False when another job has it.
    let claimHashes: @Sendable (_ hash: InfoHash, _ job: Job.ID) -> Bool
    let settings: @Sendable () -> Settings
    let bans: BanList
    let statistics: StatisticsKeeper
    let writeCache: WriteCache
    /// Tests make single steps of a move fail.
    let moveFault: @Sendable (TorrentMover.Step) throws(StorageError) -> Void
}

/// One active torrent: its peers, its pieces, its trackers (spec/13). All state is confined to one
/// serial queue; disk and hash work happens elsewhere and posts its results back here.
actor TorrentSession: QueueActor {
    static let tickInterval = Duration.milliseconds(250)
    static let checkpointInterval = Duration.seconds(5)
    /// How long the trackers get to hear `stopped`.
    static let farewellLimit = Duration.seconds(3)
    static let lingerLimit = Duration.seconds(5)
    /// Requests a peer may have waiting with us; told to peers in the extension handshake.
    static let advertisedQueue = 250
    static let maximumStrikes = 3
    /// A magnet link gives up after this long without any part of the metadata.
    static let metadataLimit = Duration.seconds(10 * 60)

    enum Phase { case preparing, metadata, checking, downloading, finishing, seeding, draining, stopping }

    enum End {
        case pause
        case enginePause(PauseReason)
        case cancel(deleteFiles: Bool)
        case fail(EngineError)
        case seedingDone(SeedingState.StopReason)
    }

    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.session")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    nonisolated let job: Job
    /// As the job names it: the key of its files. `identity` has every hash known by now.
    nonisolated let infoHash: InfoHash
    var identity: InfoHash
    var hashWork = HashWork()
    var webSeeds = WebSeeds()
    let services: TorrentServices
    private(set) var peerID: PeerID
    let capabilities: PeerCapabilities
    var limits: SessionLimits
    var settingsSeedPolicy: SeedPolicy
    /// What decides when the owner has not chosen an order.
    let baseStrategy: any PieceSelecting
    var strategy: any PieceSelecting { OrderedPieces.strategy(options, content, base: baseStrategy) }
    var options: TorrentOptions
    /// Set while each piece is shown to one peer at a time.
    var superSeeder: SuperSeeder?
    private let trustsResume: Bool
    /// Everything is saved and closed, and the trackers know.
    private let onEnd: @Sendable (TorrentSession) -> Void
    /// The last event has been sent; only the trackers are still to be told.
    private let onStop: @Sendable () -> Void

    // MARK: State

    var phase = Phase.preparing {
        didSet {
            #if DEBUG
            // Woken in the step that enters the phase, so they are next on the queue. At the end all
            // are woken: nothing they wait for comes any more.
            let isOver = phase == .stopping
            let woken = phaseWaiters.filter { isOver || $0.phase == phase }
            phaseWaiters.removeAll { isOver || $0.phase == phase }
            for waiter in woken { waiter.continuation.resume() }
            #endif
        }
    }
    #if DEBUG
    /// For tests: who waits for a phase that may last no longer than one step.
    var phaseWaiters: [(phase: Phase, continuation: CheckedContinuation<Void, Never>)] = []
    #endif
    private var output: AsyncStream<JobEvent>.Continuation?
    private var checkFraction = 0.0
    /// The record on disk must keep asking for a check until one has run to its end.
    private var isCheckUnfinished = false
    private var isCheckCancelled = false
    /// "Check Files" was asked for, and what was known before still is.
    private var canCancelCheck = false
    /// Commands that came while the torrent was opening, in their order. Each begins when the one before is done.
    private var waiting: [() -> Void] = []
    private var isCatchingUp = false
    private var isCheckWaiting = false
    private var isCheckingAll = false
    private var metadataDeadline = Duration.zero
    var content: TorrentContent?
    /// Changes when the pieces are checked again: results of older work are ignored.
    var epoch = 0
    var schedule: TrackerSchedule
    private var trackerKey = UInt32.random(in: .min ... .max)
    private var announces: [Int: Task<Void, Never>] = [:]
    /// Which of them says `completed`, by the tracker's address. It is waited for at the end.
    private var completing: [String: Int] = [:]
    private var announceCounter = 0
    private var hasEditedTrackers: Bool
    /// The hashes each tracker has accepted.
    private var announcedHashes: [String: Set<Digest20>] = [:]

    var peers: [SourceID: Peer] = [:]
    var known: [PeerAddress: KnownPeer] = [:]
    var nextSourceID = 0
    var strikes: [PeerAddress: Int] = [:]
    /// Of all torrents.
    var banned: Set<PeerAddress> { services.bans.keys }
    var selfAddresses: Set<PeerAddress> = []
    /// Who sent which block of pieces that failed, until the right bytes show who lied.
    var suspects: [Int: [Suspect]] = [:]
    /// Blocks can be judged after their sender has left.
    var identities: [SourceID: PeerIdentity] = [:]
    var choker = Choker()
    /// A peer refused requests: others can have them at once.
    var hasReleasedBlocks = false
    var nextChoke = Duration.zero
    private var nextInterestCheck = Duration.zero
    private var nextCheckpoint = Duration.zero
    private var isSaving = false

    var handlers: [any PeerExtension] = []
    private(set) var host: ExtensionHost?
    private var activeSources: [any PeerSourcing] = []

    var downloadMeter = RateMeter()
    var uploadMeter = RateMeter()
    /// Payload moved since this session started, for trackers.
    var sessionDownloaded: Int64 = 0
    var sessionUploaded: Int64 = 0
    /// Totals over the life of the job.
    var uploaded: Int64
    var downloaded: Int64
    private var startedAt: Duration = .zero

    private var seedPolicy: SeedPolicy?
    private var seedingAllowed = true
    private var seedingSince: Date?
    private var seedingState: SeedingState
    private var seededSeconds = 0.0
    private var lastTick: Duration?
    /// The files moved after `finished`, and nobody has said where yet.
    private var awaitsNewPath = false
    private var isAttached = true
    private var drainDeadline: Duration?

    private var ticker: Task<Void, Never>?
    /// The files had their final names before this session. False once it gives them these itself.
    private var wasInPlace = true
    /// Gives the files their final names.
    private var finishing: Task<Result<String, StorageError>, Never>?
    var isStopping = false
    /// The move that is going on.
    var relocation: Relocation?
    /// Kept in every record until the move is over.
    var pendingMove: TorrentResume.Move?
    /// See `TorrentResume.formerPlace`.
    var formerPlace: String?
    /// Renames that are being made, by position in the list of files.
    var formerPaths: [Int: [String]] = [:]
    private var hasEnded = false
    private var endWaiters: [CheckedContinuation<Void, Never>] = []

    init(job: Job, infoHash: InfoHash, resume: Bool, services: TorrentServices, limits: SessionLimits, seedPolicy: SeedPolicy,
         capabilities: PeerCapabilities, strategy: any PieceSelecting, output: AsyncStream<JobEvent>.Continuation,
         onEnd: @escaping @Sendable (TorrentSession) -> Void, onStop: @escaping @Sendable () -> Void) {
        self.job = job
        self.infoHash = infoHash
        identity = infoHash
        self.services = services
        self.limits = limits
        self.capabilities = capabilities
        baseStrategy = strategy
        options = (job.torrent?.options ?? TorrentOptions()).normalised
        self.output = output
        self.onEnd = onEnd
        self.onStop = onStop
        trustsResume = resume
        settingsSeedPolicy = seedPolicy
        peerID = .random()
        let hasEditedTrackers = job.torrent?.hasEditedTrackers ?? false
        self.hasEditedTrackers = hasEditedTrackers
        // The owner's order stays; any other is shuffled within a tier (BEP 12).
        schedule = TrackerSchedule(job.torrent?.trackers ?? [], own: job.torrent?.ownTrackers ?? [], refusesNearby: services.refusesNearby) { if !hasEditedTrackers { $0.shuffle() } }
        self.seedPolicy = job.torrent?.seedPolicy
        seedingState = job.torrent?.seeding ?? .notStarted
        uploaded = max(0, job.torrent?.uploadedBytes ?? 0)
        downloaded = max(0, job.torrent?.downloadedBytes ?? 0)
    }

    var now: Duration { services.time.now() }
    var isComplete: Bool { content?.isFinished ?? false }
    /// Peers are welcome.
    var isNetworking: Bool { [.metadata, .downloading, .finishing, .seeding].contains(phase) }

    /// As far as is known (BEP 27): also while the piece hashes of a magnet link are on their way.
    var isPrivate: Bool { (content?.metainfo ?? hashWork.pending)?.isPrivate ?? false }

    func emit(_ event: JobEvent) { output?.yield(event) }

    /// Runs `body` on this session after a delay, unless the session is gone. `start`: read before the
    /// delay was worked out, so that a pause is never longer than it should be, however busy this Mac is.
    func after(_ delay: Duration, since start: Duration, _ body: @escaping @Sendable (isolated TorrentSession) -> Void) {
        let end = start + delay
        Task { [weak self, time = services.time] in
            guard (try? await time.sleepUntil(end)) != nil else { return }
            self?.post(body)
        }
    }

    // MARK: Starting

    func run() async {
        guard !isStopping else { return }
        startedAt = now
        ticker = Task { [weak self, time = services.time] in
            while !Task.isCancelled {
                guard (try? await time.sleep(Self.tickInterval)) != nil, let self else { return }
                await self.tick()
            }
        }
        do {
            guard let metainfo = try await loadMetainfo() else { return await fetchMetadata() }
            try joinSwarms(of: metainfo)
            guard metainfo.isHybrid || metainfo.filesWithoutLayer.isEmpty else { return await fetchMetadata(pending: metainfo) }
            try await open(metainfo)
        } catch let error as EngineError {
            await end(.fail(error))
        } catch let error as StorageError {
            await end(self.end(for: error))
        } catch {
            await end(.fail(.invalidTorrent("\(type(of: error))")))
        }
    }

    /// nil for a magnet link whose metadata has not been fetched yet.
    private func loadMetainfo() async throws -> Metainfo? {
        let files = services.files
        let hash = infoHash
        let source = job.primaryURL
        let stored = await Self.offQueue { () -> Data? in
            files.loadMetainfo(hash)
                ?? source.flatMap { $0.isFileURL ? TorrentFiles.read($0, limit: BencodeDecoder.metainfoLimit) : nil }
        }
        guard let stored else {
            if source?.scheme?.lowercased() == "magnet" { return nil }
            throw EngineError.invalidTorrent("The stored torrent file is missing.")
        }
        // Checks the piece hashes of a version 2 torrent, which is work for the hash queue.
        let metainfo = try await Self.offQueue { Result { try Metainfo(torrentFile: stored, isStored: true) } }.get()
        guard metainfo.infoHash.covers(hash) else { throw EngineError.invalidTorrent("The stored torrent file belongs to another torrent.") }
        return metainfo
    }

    private nonisolated static func offQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            HashQueue.shared.async { continuation.resume(returning: work()) }
        }
    }

    /// `pending`: the metadata is there, but not all piece hashes.
    private func fetchMetadata(pending: Metainfo? = nil) async {
        guard !isStopping else { return }
        let fetcher = pending == nil ? services.metadataFetcher?() : nil
        guard fetcher != nil || pending != nil else {
            emit(.warning(.media("Getting torrent information from other peers is not available yet.")))
            return await end(.fail(.metadataTimeout))
        }
        if let uri = job.torrent?.magnet ?? job.primaryURL?.absoluteString, let link = try? MagnetLink(uri) {
            if !hasEditedTrackers { schedule.merge(link.trackers, now: now) }
            addPeers(link.peers, .magnet)
        }
        if let pending, !hasEditedTrackers { schedule.merge(pending.trackers, now: now) }
        _ = await services.preparePort()
        guard !isStopping else { return }
        phase = .metadata
        nextCommand()
        metadataProgressed()
        hashWork.pending = pending
        startHandlers(with: fetcher)
        startPeerSources()
        if let pending { fetchLayers(of: pending) }
    }

    private func startHandlers(with fetcher: (any MetadataFetching)?) {
        let host = ExtensionHost(self)
        self.host = host
        // The fetcher also answers other peers once the metadata is there, so it is always present.
        handlers = (fetcher ?? services.metadataFetcher?()).map { [$0] } ?? []
        handlers += services.extensions.map { $0() }
        fetcher?.begin(infoHash, host)
    }

    private func startPeerSources() {
        guard !isPrivate, activeSources.isEmpty else { return }
        activeSources = services.peerSources
        for source in activeSources {
            // Trackers insist on a port; here it is only told when somebody listens on it.
            // Neighbours do not come through the router, so they need the port on this Mac.
            let isLocal = source.kind == .local
            let port = { @Sendable [port = services.port] in port().listening.map { isLocal ? $0 : port().announced } }
            source.start(identity, port: port) { [weak self, kind = source.kind] found in
                self?.post { session in
                    // Not after the torrent has turned out to be private.
                    if !session.isPrivate, !session.activeSources.isEmpty { session.addPeers(found, kind) }
                }
            }
        }
    }

    /// Called through `ExtensionHost` when a part of the metadata has arrived.
    func metadataProgressed() { metadataDeadline = now + Self.metadataLimit }

    /// The metadata says that this torrent is private: everything a private torrent must not use is
    /// stopped, and peers found that way are left.
    private func becamePrivate() {
        for source in activeSources { source.stop(identity) }
        activeSources = []
        handlers.removeAll(where: \.isForbiddenForPrivateTorrents)
        for (address, peer) in known where [.dht, .exchange, .local, .owner].contains(peer.origin) {
            if let id = peer.connection, let peer = peers[id] { disconnect(peer, .useless) }
            known[address] = nil
        }
    }

    /// Called through `ExtensionHost`.
    func metadataArrived(_ rawInfo: Data) -> Bool {
        let found = InfoHash(sha1: identity.v1 != nil, sha256: identity.v2 != nil, of: rawInfo)
        guard phase == .metadata, hashWork.pending == nil else { return found.covers(identity) }
        guard found.covers(identity) else {
            // A magnet link with two hashes that belong to different torrents.
            guard found.v1 == identity.v1 && found.v1 != nil || found.v2 == identity.v2 && found.v2 != nil else { return false }
            Task { await end(.fail(.hybridMismatch)) }
            return true
        }
        phase = .preparing
        let trackers = schedule.addresses
        let webSeeds = job.torrent?.webSeeds ?? []
        Task {
            do {
                let metainfo = try Metainfo(rawInfo: rawInfo, trackers: trackers, webSeeds: webSeeds)
                let (files, hash) = (services.files, infoHash)
                let isSaved = await Self.offQueue { (try? files.saveMetainfo(metainfo.torrentFile(), for: hash)) != nil }
                guard isSaved else { return await end(.fail(.diskError(errno: EIO))) }
                guard !isStopping else { return }
                if metainfo.isPrivate { becamePrivate() }
                try joinSwarms(of: metainfo)
                guard metainfo.isHybrid || metainfo.filesWithoutLayer.isEmpty else {
                    phase = .metadata
                    hashWork.pending = metainfo
                    return fetchLayers(of: metainfo)
                }
                try await open(metainfo)
            } catch let error as EngineError {
                await end(.fail(error))
            } catch let error as StorageError {
                await end(end(for: error))
            } catch {
                await end(.fail(.metadataTimeout))
            }
        }
        return true
    }

    /// The piece hashes of a version 2 magnet link are complete.
    func proceed(with metainfo: Metainfo) {
        guard phase == .metadata else { return }
        phase = .preparing
        Task {
            do {
                let (files, hash) = (services.files, infoHash)
                let isSaved = await Self.offQueue { (try? files.saveMetainfo(metainfo.torrentFile(), for: hash)) != nil }
                guard isSaved else { return await end(.fail(.diskError(errno: EIO))) }
                try await open(metainfo)
            } catch let error as EngineError {
                await end(.fail(error))
            } catch let error as StorageError {
                await end(end(for: error))
            } catch {
                await end(.fail(.diskError(errno: EIO)))
            }
        }
    }

    /// Changes the hashes under which other sources than trackers look for peers.
    func restartSources(_ change: () -> Void) {
        let wasRunning = !activeSources.isEmpty
        for source in activeSources { source.stop(identity) }
        activeSources = []
        change()
        if wasRunning { startPeerSources() }
    }

    var hasStopped: Bool { isStopping }

    /// Prepares the files, checks them if needed, and goes on the network.
    private func open(_ metainfo: Metainfo) async throws {
        guard !isStopping else { return }
        let isSeedingJob = job.status == .completed
        let moveFault = services.moveFault
        let files = services.files
        let hash = infoHash
        let resume = trustsResume ? await Self.offQueue { files.settledResume(hash, metainfo, moveFault) } : nil
        if let resume {
            uploaded = max(uploaded, resume.uploaded)
            downloaded = max(downloaded, resume.downloaded)
            seededSeconds = max(0, resume.seededSeconds)
            pendingMove = resume.move
            formerPlace = resume.formerPlace
            addPeers(resume.peers.prefix(TorrentResume.maximumPeers).compactMap { PeerAddress($0) }, .resume)
        }
        if !hasEditedTrackers { schedule.merge(metainfo.trackers, now: now) }

        // The record knows the newest names: it is written before the job is.
        let saved = job.torrent?.files.isEmpty == false ? job.torrent?.files : nil
        let selection = TorrentContent.selection(metainfo, saved: saved.map { resume?.merged($0) ?? $0 })
        guard selection.contains(where: \.wanted) else { throw EngineError.invalidTorrent("No file is selected.") }
        let wanted = TorrentContent.wanted(metainfo, selection)
        let settings = services.settings()

        var directory = job.destinationDirectory
        let root: String
        // Complete, but stopped before anybody heard of it.
        let unannounced = isSeedingJob ? nil : await completedPath(metainfo, resume, selection, wanted)
        let isInPlace = isSeedingJob || unannounced != nil
        if isInPlace {
            guard var final = unannounced ?? job.finalPath, final.hasPrefix("/"), final != "/" else { throw EngineError.filesMissing }
            // They were moved, and the app stopped before the job knew.
            if let resume { final = resume.place(insteadOf: final) }
            let url = URL(filePath: final, directoryHint: .notDirectory)
            directory = url.deletingLastPathComponent().path(percentEncoded: false)
            root = url.lastPathComponent
        } else {
            if let resume, let partial = resume.partialElsewhere(than: directory) { directory = partial }
            // "Skip hash check", or files that are complete already: they are taken as they are.
            if resume == nil, try await adoptExisting(metainfo, selection, directory, finalName(metainfo)) { return await startNetworking() }
            if let resume, try await adoptFinished(metainfo, selection, resume) { return await startNetworking() }
            guard !isStopping else { return }
            root = try await partName(metainfo, resume, in: directory)
        }
        var layout = FileLayout(directory: directory, root: root, metainfo: metainfo, files: selection)
        for (index, file) in zip(metainfo.visibleFiles, resume?.files ?? []) where !layout.isSingleFile {
            if let former = file.formerPath, TorrentContent.isSafe(former) { layout.former[index] = former }
        }
        if settings.torrentPartSuffix, !isInPlace { layout.suffixed = layout.suffixable }
        if layout.directory.count > 1, layout.directory.hasSuffix("/") { layout.directory.removeLast() }
        let geometry = PieceGeometry(metainfo)
        let storage = TorrentStorage(geometry: geometry, layout: layout, isWritable: !isInPlace, preallocation: settings.torrentPreallocation)
        let present: [Bool], found: [Bool]
        do throws(StorageError) {
            if !isInPlace, let resume, !resume.needsCheck, try await Self.isDataMissing(resume, storage, geometry, wanted) { throw StorageError(code: ENOENT, path: root) }
            present = try await storage.prepare()
            found = try await storage.found()
        } catch {
            if error.isMissing, error.path.isEmpty {
                throw isSeedingJob ? EngineError.filesMissing : EngineError.destinationMissing(path: directory)
            }
            if isSeedingJob, error.isMissing { throw EngineError.filesMissing }
            throw error
        }
        // One of another size is damaged.
        if isSeedingJob, zip(wanted, found).contains(where: { $0 && !$1 }) { throw EngineError.filesMissing }
        guard !isStopping else { return await storage.closeFiles() }
        content = TorrentContent(metainfo: metainfo, files: selection, storage: storage, path: layout.rootPath,
                                 isFinished: isInPlace, strategy: strategy)
        // Renames that were announced but never made are taken back.
        let paths = await storage.layout.paths
        for (visible, index) in metainfo.visibleFiles.enumerated() where !layout.isSingleFile { content?.setPath(paths[index], ofFile: visible) }

        updateOrder()
        // Trust the record only as far as the files it speaks of are there.
        var verified: Bitfield?
        if let resume, !resume.needsCheck, resume.path == layout.rootPath || isInPlace,
           let pieces = Bitfield(count: metainfo.pieceCount, wire: resume.pieces) {
            verified = pieces
        }
        if let trusted = verified {
            let usable = Self.dropMissing(trusted, PieceGeometry(metainfo), present)
            setVerified(usable)
            findUnconfirmed()
            if let resume {
                let changed = await Self.changedPieces(resume, storage, geometry)
                if changed.setCount > 0 { try await check(present, only: changed) }
                guard !isStopping else { return }
                // The job does not know yet that it was finished, so it cannot be told that the files are damaged.
                if unannounced != nil, self.content?.picker.isComplete == false { throw EngineError.filesMissing }
            }
        } else if options.skipsCheck, resume == nil, isSeedingJob, !zip(wanted, present).contains(where: { $0 && !$1 }) {
            // The owner says that they are right.
            setVerified(Self.dropMissing(Bitfield(count: metainfo.pieceCount, filled: true), PieceGeometry(metainfo), present))
        } else if zip(metainfo.files, found).contains(where: { !$0.isPadding && $1 }) {
            try await check(found)
        }
        await forgetAbandoned()
        await dropSuffixes()
        guard !isStopping, let content else { return }

        // With full allocation the space is taken already.
        if !isInPlace, settings.torrentPreallocation == .sparse {
            let needed = content.wantedTotal - content.received
            if let available = await storage.availableBytes(), needed > available {
                throw EngineError.insufficientDiskSpace(needed: needed, available: available)
            }
        }
        emit(.metadata(state()))
        if isSeedingJob {
            guard content.picker.isComplete, !zip(wanted, present).contains(where: { $0 && !$1 }) else { return await end(.seedingDone(.damaged)) }
            if isPolicyMet { return await end(.seedingDone(.policyMet)) }
            beginSeeding()
        } else if let unannounced {
            phase = .finishing
            await finished(unannounced)
            guard !isStopping else { return }
        }
        await startNetworking()
    }

    /// Where the files of a finished download are, when the job does not know yet that it is one.
    private func completedPath(_ metainfo: Metainfo, _ resume: TorrentResume?, _ selection: [TorrentFile], _ wanted: [Bool]) async -> String? {
        guard let resume, resume.isComplete, !resume.needsCheck, resume.jobID == job.id, resume.path.hasPrefix("/"), resume.path != "/",
              let pieces = Bitfield(count: metainfo.pieceCount, wire: resume.pieces)
        else { return nil }
        let geometry = PieceGeometry(metainfo)
        for (index, isWanted) in wanted.enumerated() where isWanted {
            for piece in geometry.pieces(ofFile: index).map(Array.init) ?? [] where !pieces[piece] { return nil }
        }
        let layout = FileLayout(path: resume.path, metainfo: metainfo, files: selection)
        let storage = TorrentStorage(geometry: geometry, layout: layout, isWritable: false)
        let present = try? await storage.prepare()
        await storage.closeFiles()
        guard let present, !zip(wanted, present).contains(where: { $0 && !$1 }) else { return nil }
        return resume.path
    }

    /// The app stopped after the files had got their final names and before the record said so.
    private func adoptFinished(_ metainfo: Metainfo, _ selection: [TorrentFile], _ resume: TorrentResume) async throws -> Bool {
        guard !resume.isComplete, resume.path.hasPrefix("/"), resume.path.hasSuffix(FileName.partSuffix), !Self.exists(resume.path) else { return false }
        let directory = (resume.path as NSString).deletingLastPathComponent
        // As `TorrentStorage.finish` looks for a name that is free.
        var names: [String] = []
        _ = FileName.deduplicated(finalName(metainfo)) { name in
            let isThere = names.count < 100 && Self.exists((directory as NSString).appendingPathComponent(name))
            if isThere { names.append(name) }
            return isThere
        }
        for name in names { if try await adoptExisting(metainfo, selection, directory, name, resume) { return true } }
        return false
    }

    /// The whole torrent is in the destination folder already, under its final name. Unless the owner
    /// vouches for the files every piece is checked, and nothing is used when one is wrong.
    private func adoptExisting(_ metainfo: Metainfo, _ selection: [TorrentFile], _ directory: String, _ name: String,
                               _ resume: TorrentResume? = nil) async throws -> Bool {
        var layout = FileLayout(directory: directory, root: name, metainfo: metainfo, files: selection)
        if layout.directory.count > 1, layout.directory.hasSuffix("/") { layout.directory.removeLast() }
        let geometry = PieceGeometry(metainfo)
        let storage = TorrentStorage(geometry: geometry, layout: layout, isWritable: false)
        guard await storage.hasRoot(), let present = try? await storage.prepare(),
              !zip(TorrentContent.wanted(metainfo, selection), present).contains(where: { $0 && !$1 }), !isStopping
        else {
            await storage.closeFiles()
            return false
        }
        content = TorrentContent(metainfo: metainfo, files: selection, storage: storage, path: layout.rootPath, isFinished: false, strategy: strategy)
        if options.skipsCheck, resume == nil {
            setVerified(Self.dropMissing(Bitfield(count: metainfo.pieceCount, filled: true), geometry, present))
        } else {
            try await check(present, isSaved: false)
        }
        if let content, let recorded = resume.flatMap({ Bitfield(count: metainfo.pieceCount, wire: $0.pieces) }) {
            // Pieces shared with files nobody wants cannot be checked any more: that part is deleted. They were right.
            var pieces = content.picker.verified
            for piece in recorded.indexes where !pieces[piece] {
                let spans = geometry.spans(offset: geometry.offset(of: piece), length: geometry.size(of: piece))
                if spans.contains(where: { !present[$0.file] }) { pieces[piece] = true }
            }
            setVerified(pieces)
        }
        guard !isStopping else { return false }
        if content?.picker.isComplete == true {
            emit(.metadata(state()))
            return true
        }
        content = nil
        await storage.closeFiles()
        return false
    }

    /// `strategy` reads the content, so it is worked out before the content changes.
    private func setVerified(_ pieces: Bitfield) {
        let strategy = strategy
        content?.setVerified(pieces, strategy: strategy)
    }

    /// The order depends on the options and on which files are wanted.
    private func updateOrder() {
        let strategy = strategy
        content?.picker.strategy = strategy
    }

    private static func dropMissing(_ pieces: Bitfield, _ geometry: PieceGeometry, _ present: [Bool]) -> Bitfield {
        var result = pieces
        for (index, isPresent) in present.enumerated() where !isPresent {
            for piece in geometry.pieces(ofFile: index).map(Array.init) ?? [] { result[piece] = false }
        }
        return result
    }

    /// The name of the partial file or folder. Another torrent with the same name gets another one.
    private func partName(_ metainfo: Metainfo, _ resume: TorrentResume?, in directory: String) async throws -> String {
        let directory = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        if let resume, !resume.isComplete, resume.path.hasPrefix(directory + "/"), resume.path.hasSuffix(FileName.partSuffix),
           !resume.path.dropFirst(directory.count + 1).contains("/") {
            return String(resume.path.dropFirst(directory.count + 1))
        }
        let files = services.files
        let others = await Self.offQueue { Set(files.allResumes().filter { !$0.isComplete }.map { [$0.infoHash, $0.path] }) }
        let name = finalName(metainfo)
        for attempt in 0..<1_000 {
            let candidate = FileName.partFileName(for: name, attempt: attempt)
            let path = directory + "/" + candidate
            guard !others.contains(where: { $0[0] != infoHash.hex && $0[1] == path }), !services.isPathInUse(path, job.id) else { continue }
            // What is there without a record is taken for ours and checked, unless another download has it.
            var information = stat()
            if lstat(path, &information) == 0, await Self.offQueue({ [id = job.id] in files.isPartialFileOfOther(path, than: id) }) { continue }
            return candidate
        }
        throw EngineError.permissionDenied(path: directory)
    }

    private func finalName(_ metainfo: Metainfo) -> String { job.explicitName ? FileName.sanitise(job.name) : metainfo.name }

    /// Pieces of files that are not as they were when they were recorded.
    private nonisolated static func changedPieces(_ resume: TorrentResume, _ storage: TorrentStorage, _ geometry: PieceGeometry) async -> Bitfield {
        var result = Bitfield(count: geometry.pieceCount)
        guard let stamps = try? await storage.stamps() else { return result }
        let visible = geometry.files.indices.filter { !geometry.files[$0].isPadding }
        for (index, file) in zip(visible, resume.files) {
            guard let recorded = file.stamp, let stamp = stamps[index], stamp != recorded else { continue }
            for piece in geometry.pieces(ofFile: index).map(Array.init) ?? [] { result[piece] = true }
        }
        return result
    }

    /// What was downloaded has gone. Beginning again is for the owner to decide.
    private nonisolated static func isDataMissing(_ resume: TorrentResume, _ storage: TorrentStorage, _ geometry: PieceGeometry,
                                                  _ wanted: [Bool]) async throws(StorageError) -> Bool {
        guard let pieces = Bitfield(count: geometry.pieceCount, wire: resume.pieces), pieces.setCount > 0 else { return false }
        for (index, isThere) in try await storage.survey().enumerated() where wanted[index] && !isThere {
            // At the edges a piece may have been fetched for a neighbour.
            for piece in geometry.pieces(ofFile: index).map(Array.init) ?? [] where pieces[piece] {
                if geometry.spans(offset: geometry.offset(of: piece), length: geometry.size(of: piece)).allSatisfy({ $0.file == index }) { return true }
            }
        }
        return false
    }

    private nonisolated static func exists(_ path: String) -> Bool {
        var information = stat()
        return lstat(path, &information) == 0
    }

    /// The pieces shared with files that were left out are not all there once the pads are gone. They
    /// are not wanted, and nobody is told of them.
    private func forgetAbandoned() async {
        guard let content, content.isFinished, !content.metainfo.isSingleFile, content.files.contains(where: { !$0.wanted }) else { return }
        guard let present = try? await content.storage.survey(), let current = self.content else { return }
        let wanted = TorrentContent.wanted(current.metainfo, current.files)
        var pieces: Set<Int> = []
        for index in wanted.indices where !wanted[index] && !present[index] {
            pieces.formUnion(current.geometry.pieces(ofFile: index).map(Array.init) ?? [])
        }
        self.content?.forget(pieces.sorted())
    }

    /// Files that are complete get their real names.
    private func dropSuffixes() async {
        guard let content, !content.isFinished else { return }
        let suffixed = await content.storage.layout.suffixed
        guard !suffixed.isEmpty else { return }
        for index in content.completeFiles.intersection(suffixed) { try? await content.storage.dropSuffix(index) }
    }

    /// For the client: where this session keeps its files.
    var partialPath: String? { content?.path }

    // MARK: Commands while the torrent opens

    /// Its files are being looked at. The queue may call it seeding already.
    private var isOpening: Bool { !isStopping && (phase == .preparing || phase == .checking && !canCancelCheck) }

    /// Waits until the torrent is open and the commands before this one are done. True when `nextCommand`
    /// has to be called at the end.
    func turn() async -> Bool {
        guard isOpening || isCatchingUp else { return false }
        await withCheckedContinuation { continuation in waiting.append { continuation.resume() } }
        return true
    }

    func nextCommand() {
        isCatchingUp = !waiting.isEmpty
        if isCatchingUp { waiting.removeFirst()() }
    }

    /// "Check Files", now or as soon as the torrent is open.
    func requestCheck() {
        guard isOpening || isCatchingUp else {
            Task { await recheck() }
            return
        }
        // Everything is being checked as it is.
        guard !isCheckWaiting, !(isOpening && isCheckingAll) else { return }
        isCheckWaiting = true
        waiting.append { [self] in
            let isWanted = isCheckWaiting
            isCheckWaiting = false
            Task {
                if isWanted { await recheck() }
                nextCommand()
            }
        }
    }

    // MARK: Checking files

    /// Hashes every piece whose files are there, or only those of `only` that count as right. Fills in `content`.
    private func check(_ present: [Bool], only: Bitfield? = nil, isSaved: Bool = true) async throws {
        guard let content else { return }
        let previous = phase
        phase = .checking
        checkFraction = 0
        isCheckUnfinished = true
        isCheckCancelled = false
        let before = content.picker.verified
        epoch += 1
        let (geometry, storage, verifier) = (content.geometry, content.storage, content.verifier)
        forgetDoubts()
        isCheckingAll = only == nil
        if isCheckingAll { isCheckWaiting = false }
        defer { isCheckingAll = false }
        var candidates = Self.dropMissing(only ?? Bitfield(count: geometry.pieceCount, filled: true), geometry, present).indexes
        var verified = Bitfield(count: geometry.pieceCount)
        if only != nil {
            candidates.removeAll { !before[$0] }
            verified = before
            for piece in candidates { verified[piece] = false }
        }
        // One for each fast core at least, but not more than 64 MiB in memory.
        let width = max(1, min(max(8, TorrentCreator.fastCores), Int(64 * 1024 * 1024 / geometry.pieceLength)))
        var done = 0

        try await withThrowingTaskGroup(of: (Int, PieceCheck).self) { group in
            func add(_ piece: Int) {
                group.addTask {
                    let data: Data
                    do { data = try await storage.read(piece: piece, offset: 0, length: geometry.size(of: piece)) } catch let error as StorageError {
                        if error.isMissing { return (piece, .wrong(leaves: nil)) }
                        throw error
                    }
                    return (piece, await Self.offQueue { verifier.check(piece: piece, [data]) })
                }
            }
            var next = candidates.makeIterator()
            for _ in 0..<width { if let piece = next.next() { add(piece) } }
            while let (piece, result) = try await group.next() {
                switch result {
                case .valid(let node):
                    verified[piece] = true
                    if let node { confirmLater(piece, node) }
                case .wrong, .unmatched: break
                case .disagreement: throw EngineError.hybridMismatch
                }
                done += 1
                checkFraction = Double(done) / Double(max(candidates.count, 1))
                if isStopping || isCheckCancelled {
                    group.cancelAll()
                    return
                }
                if let piece = next.next() { add(piece) }
            }
        }
        guard !isStopping else { return }
        phase = previous
        isCheckUnfinished = false
        setVerified(isCheckCancelled ? before : verified)
        isCheckCancelled = false
        await forgetAbandoned()
        if isSaved { await save() }
    }

    /// "Check Files": verifies everything again. Peers come back afterwards.
    func recheck() async {
        guard let content, relocation == nil, [.downloading, .seeding].contains(phase) else { return }
        phase = .checking
        canCancelCheck = true
        defer { canCancelCheck = false }
        checkFraction = 0
        isCheckUnfinished = true
        epoch += 1
        suspects = [:]
        disconnectAll()
        // If this is interrupted, the next start must begin it again.
        await save(needsCheck: true)
        do {
            let storage = content.storage
            let sizes = try await storage.prepare()
            let found = try await storage.found()
            let wanted = TorrentContent.wanted(content.metainfo, content.files)
            // The owner may know where they are. The record goes on asking for a check.
            if content.isFinished, zip(wanted, found).contains(where: { $0 && !$1 }) { return await end(.seedingDone(.filesMissing)) }
            guard !isStopping else { return }
            try await check(found)
            guard !isStopping, let checked = self.content else { return }
            if checked.isFinished {
                guard checked.picker.isComplete, !zip(wanted, sizes).contains(where: { $0 && !$1 }) else { return await end(.seedingDone(.damaged)) }
                phase = .seeding
            } else {
                phase = .downloading
                if checked.picker.isComplete { return finishDownload() }
            }
            for address in known.keys where known[address]?.connection == nil { known[address]?.nextAttempt = .zero }
        } catch let error as StorageError {
            await end(checkedEnd(for: error))
        } catch let error as EngineError {
            await end(.fail(error))
        } catch {
            await end(.fail(.diskError(errno: EIO)))
        }
    }

    /// Everything is as it was before "Check Files".
    func cancelCheck() {
        isCheckWaiting = false
        if phase == .checking, canCancelCheck { isCheckCancelled = true }
    }

    // MARK: Running

    private func startNetworking() async {
        defer { nextCommand() }
        _ = await services.preparePort()
        guard !isStopping, let content else { return }
        phase = content.isFinished ? .seeding : .downloading
        nextCheckpoint = now + Self.checkpointInterval
        if handlers.isEmpty { startHandlers(with: nil) }
        if content.metainfo.isPrivate { handlers.removeAll(where: \.isForbiddenForPrivateTorrents) }
        startPeerSources()
        updateSuperSeeding(isEarly: true)
        for peer in peers.values where peer.isReady {
            // What was found on disk after we told them what we have.
            if superSeeder == nil { for piece in content.picker.verified.indexes { send(.have(piece), to: peer) } }
            adoptEarlyState(of: peer)
            showNextPiece(to: peer)
        }
        if content.metainfo.isHybrid {
            fetchLayers(of: content.metainfo)
            compareHashSets()
        }
        if !content.isFinished, content.picker.isComplete { return finishDownload() }
        await startWebSeeds()
        guard !isStopping else { return }
        tick()
    }

    private func tick() {
        let now = now
        let elapsed = lastTick.map { (now - $0).seconds } ?? 0
        lastTick = now
        services.writeCache.report(job.id, content?.picker.bufferedBytes ?? 0)
        downloadMeter.update(now: now)
        uploadMeter.update(now: now)
        if phase == .draining {
            if peers.isEmpty || drainDeadline.map({ now >= $0 }) ?? true { Task { await self.end(.seedingDone(.policyMet)) } }
            return
        }
        guard isNetworking else {
            if phase == .checking { emitProgress() }
            return
        }
        maintainPeers(now)
        if phase == .metadata, now >= metadataDeadline {
            // Spec/13 section 8.2 item 6. Addresses that never answered are not peers found.
            let error = known.values.contains(where: \.hasConnected) ? EngineError.metadataTimeout : .noPeers
            Task { await self.end(.fail(error)) }
            return
        }
        if now >= nextInterestCheck {
            nextInterestCheck = now + .seconds(1)
            for peer in peers.values where peer.isReady { updateInterest(peer) }
        }
        if now >= nextChoke { rechoke(now) }
        // What was taken from those who send nothing goes to others first.
        for peer in peers.values where peer.isReady && !peer.isSnubbed { requestMore(peer) }
        for peer in peers.values where peer.isReady && peer.isSnubbed { requestMore(peer) }
        maintainWebSeeds(now)
        maintainHashes(now)
        announceDue(now)
        scrapeDue(now)
        connectMore(now)
        if let host { for handler in handlers { handler.tick(now, host) } }
        if phase == .seeding {
            seededSeconds += elapsed
            if isPolicyMet { return drain() }
        }
        if now >= nextCheckpoint, content != nil {
            nextCheckpoint = now + Self.checkpointInterval
            if !isSaving {
                isSaving = true
                Task {
                    await self.save()
                    self.isSaving = false
                }
            }
        }
        emitProgress()
    }

    private func emitProgress() {
        guard output != nil else { return }
        let received = content?.received ?? 0
        let total = content?.wantedTotal
        let rate = downloadMeter.bytesPerSecond
        let eta: Duration? = if let total, rate > 0, phase == .downloading, now - startedAt >= .seconds(3) {
            .seconds(Double(total - received) / rate)
        } else { nil }
        let rows = schedule.rows(now)
        var sources = rows.enumerated().map { index, row in
            SourceStatus(index: index, host: row.host, state: row.sourceState)
        }
        for (kind, name) in [(PeerOrigin.dht, "DHT"), (.exchange, "Peer exchange"), (.local, "Local network")] {
            let count = connected(from: kind)
            if count > 0 { sources.append(SourceStatus(index: sources.count, host: name, state: .ok, connections: count)) }
        }
        for seed in webSeeds.list {
            let state: SourceState = if seed.isDropped { .dead(reason: seed.problem ?? "") } else { seed.isProven ? .ok : .unknown }
            sources.append(SourceStatus(index: sources.count, host: seed.host, state: state, bytes: seed.downloaded,
                                        bytesPerSecond: seed.meter.bytesPerSecond, connections: seed.workers.count))
        }
        emit(.progress(JobProgress(
            jobID: job.id, received: received, total: total, bytesPerSecond: rate, eta: eta,
            connectionsActive: peers.values.count(where: \.isReady) + webSeeds.list.reduce(0) { $0 + $1.workers.count }, connectionsTarget: limits.maximumPeers,
            segments: phase == .seeding ? [] : content?.pieceRuns() ?? [], sources: sources,
            limiterActive: limits.download.contains { ($0 as? TokenBucket)?.isLimited ?? true })))
    }

    private func connected(from origin: PeerOrigin) -> Int {
        known.values.count { $0.origin == origin && $0.connection != nil }
    }

    func snapshot() -> TorrentProgress {
        let ready = peers.values.filter(\.isReady).sorted { $0.id < $1.id }
        let wanted = content?.wantedTotal ?? 0
        let phase: TorrentProgress.Phase = switch phase {
        case .metadata: .gettingMetadata
        case _ where relocation != nil: .moving(relocation?.fraction ?? 0)
        case .preparing: content == nil && job.torrent?.metadataComplete == false ? .gettingMetadata : .checking(0)
        case .checking: .checking(checkFraction)
        case .downloading, .finishing: .downloading
        case .seeding: .seeding
        case .draining, .stopping: .stopping
        }
        return TorrentProgress(
            jobID: job.id, phase: phase, downloadedBytes: downloaded, uploadedBytes: uploaded,
            ratio: wanted > 0 ? Double(uploaded) / Double(wanted) : 0,
            downloadBytesPerSecond: downloadMeter.bytesPerSecond, uploadBytesPerSecond: uploadMeter.bytesPerSecond,
            peersConnected: ready.count, seedsConnected: ready.count(where: \.isSeed), peersKnown: known.count,
            availability: (content?.picker.distributedCopies() ?? 0) + (content?.picker.verified.isComplete == true ? 1 : 0),
            files: content?.fileProgress ?? [], trackers: schedule.rows(now), peersFromDHT: connected(from: .dht),
            peersFromExchange: connected(from: .exchange), peers: ready.map { $0.row(optimistic: choker.optimistic, origin: known[$0.listenAddress ?? $0.stream.remote]?.origin) },
            peersFromLocalDiscovery: connected(from: .local), pieces: content?.pieceMap,
            webSeeds: webSeeds.list.map(\.row))
    }

    func state() -> TorrentState {
        var state = content?.metainfo.state(magnet: job.torrent?.magnet)
            ?? job.torrent ?? TorrentState(infoHash: infoHash.hex, metadataComplete: false)
        // The job keeps the name it began with.
        state.infoHash = infoHash.hex
        state.infoHashV2 = identity.v2Hex
        state.infoHashV1 = identity.v1?.hex
        if let content { state.files = content.files }
        state.trackers = schedule.addresses
        state.hasEditedTrackers = hasEditedTrackers
        state.ownTrackers = schedule.addresses.joined().filter(schedule.own.contains)
        state.uploadedBytes = uploaded
        state.downloadedBytes = downloaded
        state.seedPolicy = seedPolicy
        state.seeding = seedingState
        state.options = options
        state.path = content?.path
        return state
    }

    // MARK: Trackers

    private func announceDue(_ now: Duration) {
        for announce in schedule.due(now) {
            announceCounter += 1
            let id = announceCounter
            // A hybrid torrent is announced under both of its hashes at the same time.
            let requests = identity.wireHashes.map { hash in
                announceRequest(announcedHashes[announce.address]?.contains(hash) == true ? announce.event : announce.event == .completed ? .completed : .started, hash)
            }
            announces[id] = Task { [weak self, tracker = services.tracker] in
                let results = await Self.announce(requests, to: announce.address, tracker)
                self?.post { $0.announced(id, announce, results) }
            }
            if announce.event == .completed { completing[announce.address] = id }
        }
    }

    private nonisolated static func announce(_ requests: [AnnounceRequest], to address: String,
                                             _ tracker: any TrackerAnnouncing) async -> [(AnnounceRequest, Result<AnnounceResponse, any Error>)] {
        await withTaskGroup(of: (AnnounceRequest, Result<AnnounceResponse, any Error>).self) { group in
            for request in requests {
                group.addTask {
                    do { return (request, .success(try await tracker.announce(request, to: address))) } catch { return (request, .failure(error)) }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

    /// Trackers that know this torrent by one hash hear of the other, without waiting for their next turn.
    func announceToNewSwarms() {
        for (address, hashes) in announcedHashes {
            let requests = identity.wireHashes.filter { !hashes.contains($0) }.map { announceRequest(.started, $0) }
            guard !requests.isEmpty else { continue }
            announceCounter += 1
            let id = announceCounter
            announces[id] = Task { [weak self, tracker = services.tracker] in
                let results = await Self.announce(requests, to: address, tracker)
                self?.post { session in
                    guard session.announces.removeValue(forKey: id) != nil, !session.isStopping else { return }
                    _ = session.adopt(results, address)
                    if !session.schedule.contains(address) { session.sayGoodbye(to: [address]) }
                }
            }
        }
    }

    /// Takes the peers from the answers. The tracker works if it accepts one of the hashes.
    private func adopt(_ results: [(AnnounceRequest, Result<AnnounceResponse, any Error>)], _ address: String) -> Result<AnnounceResponse, any Error> {
        var combined: AnnounceResponse?
        var failure: (any Error)?
        for (request, result) in results {
            switch result {
            case .failure(let error): failure = error
            case .success(let response):
                announcedHashes[address, default: []].insert(request.infoHash)
                addPeers(response.peers, .tracker, swarm: request.infoHash)
                guard let other = combined else {
                    combined = response
                    continue
                }
                combined = AnnounceResponse(
                    interval: max(other.interval, response.interval), minimumInterval: [other.minimumInterval, response.minimumInterval].compactMap { $0 }.max(),
                    peers: Array(Set(other.peers + response.peers)), seeds: [other.seeds, response.seeds].compactMap { $0 }.max(),
                    leechers: [other.leechers, response.leechers].compactMap { $0 }.max())
            }
        }
        connectMore(now)
        return combined.map { .success($0) } ?? .failure(failure ?? TrackerError("The tracker could not be reached."))
    }

    private func announced(_ id: Int, _ announce: TrackerSchedule.Announce, _ results: [(AnnounceRequest, Result<AnnounceResponse, any Error>)]) {
        guard announces.removeValue(forKey: id) != nil, !isStopping else { return }
        if completing[announce.address] == id { completing[announce.address] = nil }
        guard schedule.contains(announce.address) else {
            // Removed while it was being asked.
            let accepted = results.compactMap { request, result in (try? result.get()).map { _ in request.infoHash } }
            announcedHashes[announce.address, default: []].formUnion(accepted)
            return sayGoodbye(to: [announce.address])
        }
        switch adopt(results, announce.address) {
        case .success(let response):
            schedule.succeeded(announce, response, now: now)
            // The metadata has shown another hash since this was sent.
            if results.count < identity.wireHashes.count { announceToNewSwarms() }
        case .failure(let error):
            schedule.failed(announce, (error as? TrackerError)?.message ?? "The tracker could not be reached.", now: now)
        }
    }

    private func announceRequest(_ event: AnnounceEvent, _ hash: Digest20) -> AnnounceRequest {
        // Without metadata the size is unknown; anything but 0, which would mean a seed.
        let left = content.map { $0.isFinished ? 0 : max(0, $0.wantedTotal - $0.received) } ?? 1
        return AnnounceRequest(infoHash: hash, peerID: peerID, port: services.port().announced, uploaded: sessionUploaded,
                               downloaded: sessionDownloaded, left: left, event: event, key: trackerKey,
                               wanted: event == .stopped ? 0 : 80, ipv6: services.port().listening == nil ? nil : services.ipv6())
    }

    /// Asks trackers for their numbers. Unlike an announce this does not make us part of the swarm.
    private func scrapeDue(_ now: Duration) {
        for address in schedule.dueScrapes(now) {
            announceCounter += 1
            let id = announceCounter
            announces[id] = Task { [weak self, tracker = services.tracker, hashes = identity.wireHashes] in
                let response = try? await tracker.scrape(hashes, at: address)
                self?.post { session in
                    guard session.announces.removeValue(forKey: id) != nil, !session.isStopping else { return }
                    session.schedule.scraped(address, response, now: session.now)
                }
            }
        }
    }

    /// See `TorrentDownloading.setTrackers`.
    func setTrackers(_ tiers: [[String]]) throws(TrackerListError) -> [[String]] {
        guard !isStopping, phase != .draining else { throw .notActive }
        var changed = state()
        try changed.setTrackers(tiers)
        hasEditedTrackers = true
        sayGoodbye(to: schedule.replace(changed.trackers, own: changed.ownTrackers, now: now).map(\.address))
        emit(.metadata(state()))
        return schedule.addresses
    }

    /// Trackers that the owner removed. Nobody waits for them.
    private func sayGoodbye(to removed: [String]) {
        for address in removed {
            let requests = (announcedHashes.removeValue(forKey: address) ?? []).map { announceRequest(.stopped, $0) }
            guard !requests.isEmpty else { continue }
            announceCounter += 1
            let id = announceCounter
            announces[id] = Task { [weak self, tracker = services.tracker] in
                _ = await Self.announce(requests, to: address, tracker)
                self?.post { $0.announces[id] = nil }
            }
        }
    }

    /// Another client, for everybody who knew this one: the way it is reached must not be found out by
    /// comparing, and peers must not take the new connections for doubles of the old.
    func changeIdentity() {
        peerID = .random()
        trackerKey = .random(in: .min ... .max)
    }

    func reannounce() {
        guard isNetworking else { return }
        schedule.announceSoon(now)
        for source in activeSources { source.refresh(identity) }
        for address in known.keys where known[address]?.connection == nil { known[address]?.nextAttempt = .zero }
    }

    /// Trackers and other sources hear of the new one.
    func announcedPortChanged() {
        guard isNetworking else { return }
        schedule.portChanged(now)
        restartSources {}
    }

    /// Tells the trackers goodbye, all at the same time, and gives up after 3 seconds. `completed`: what
    /// is on its way to a tracker and has to arrive first.
    private func sayGoodbye(after completed: [String: Task<Void, Never>]) async {
        defer { for task in completed.values { task.cancel() } }
        let farewells = schedule.stop().flatMap { messages in
            // One conversation for each hash the tracker knows.
            identity.wireHashes.compactMap { hash in
                let known = messages.filter { announcedHashes[$0.address]?.contains(hash) == true }
                return known.isEmpty ? nil : known.map { ($0.address, announceRequest($0.event, hash)) }
            }
        }
        guard !farewells.isEmpty else { return }
        await services.time.limit(Self.farewellLimit) { [tracker = services.tracker] in
            await withTaskGroup(of: Void.self) { group in
                for messages in farewells {
                    group.addTask {
                        for (address, request) in messages {
                            if let first = completed[address] { await withTaskCancellationHandler { await first.value } onCancel: { first.cancel() } }
                            _ = try? await tracker.announce(request, to: address)
                        }
                    }
                }
            }
        }
    }

    // MARK: Completion and seeding

    /// Every wanted piece is on disk and right.
    func finishDownload() {
        guard phase == .downloading, compareHashSets(), let content else { return }
        phase = .finishing
        stopWebSeeds()
        let storage = content.storage
        let name = finalName(content.metainfo)
        wasInPlace = !content.path.hasSuffix(FileName.partSuffix)
        // The record first: what it says is all that is known after a crash between the two.
        let (record, files) = (record(), services.files)
        let work = Task { [identity, infoHash] in
            if let record, let error = await storage.checkpoint(record, for: infoHash, in: files) { return Result<String, StorageError>.failure(error) }
            do throws(StorageError) { return Result<String, StorageError>.success(try await storage.finish(name: name, magnet: identity.magnet)) } catch { return .failure(error) }
        }
        finishing = work
        Task {
            switch await work.value {
            case .success(let path): await finished(path)
            case .failure(let error): await end(end(for: error))
            }
        }
    }

    private func finished(_ path: String) async {
        guard !isStopping, content != nil else { return }
        content?.path = path
        content?.isFinished = true
        await forgetAbandoned()
        guard !isStopping else { return }
        services.statistics.completed()
        schedule.downloadCompleted(now)
        let bytes = content?.wantedTotal ?? 0
        let elapsed = (now - startedAt).seconds
        let willSeed = seedingAllowed && !isPolicyMet
        if willSeed { beginSeeding() } else { seedingState = .stopped(seedingAllowed ? .policyMet : .byOwner) }
        await save()
        guard !isStopping else { return }
        emit(.metadata(state()))
        emit(.finished(FinishedDownload(jobID: job.id, partPath: path, bytes: bytes,
                                        averageBytesPerSecond: elapsed > 0 ? Double(sessionDownloaded) / elapsed : 0, wasInPlace: wasInPlace)))
        output?.finish()
        output = nil
        isAttached = false
        guard willSeed else {
            if case .stopped(let reason) = seedingState { await end(.seedingDone(reason)) }
            return
        }
        phase = .seeding
        updateSuperSeeding()
        for peer in Array(peers.values) {
            guard !peer.wantsNothing else {
                disconnect(peer, .useless)
                continue
            }
            // Says that we want nothing more.
            if peer.isReady, peer.handshake != nil { sendExtensionHandshake(peer) }
        }
        rechoke(now)
    }

    private func beginSeeding() {
        let since = Date.now.roundedToMilliseconds
        seedingState = .active(since: since)
    }

    private var isPolicyMet: Bool {
        guard let content else { return false }
        return switch seedPolicy ?? settingsSeedPolicy {
        case .stopWhenComplete: true
        case .untilRatio(let ratio): Double(uploaded) >= ratio * Double(content.wantedTotal)
        case .untilMinutes(let minutes): seededSeconds >= Double(minutes) * 60
        case .forever: false
        }
    }

    /// The goal is reached: lets what was sent arrive before the connections close.
    private func drain() {
        phase = .draining
        drainDeadline = now + Self.lingerLimit
        for peer in Array(peers.values) {
            guard peer.isReady else {
                disconnect(peer, .useless)
                continue
            }
            peer.uploads = []
            peer.amChoking = true
            flush(peer)
            peer.stream.finishWriting()
        }
    }

    /// The job was started again after post-processing: its files may be elsewhere now.
    /// False when this session is not one that seeds, or is ending.
    func attach(_ job: Job, _ output: AsyncStream<JobEvent>.Continuation) async -> Bool {
        guard phase == .seeding, !isAttached, job.status == .completed, let path = job.finalPath, let content else { return false }
        isAttached = true
        self.output = output
        if path != content.path || awaitsNewPath {
            let url = URL(filePath: path, directoryHint: .notDirectory)
            let layout = FileLayout(directory: url.deletingLastPathComponent().path(percentEncoded: false), root: url.lastPathComponent,
                                    metainfo: content.metainfo, files: content.files)
            let storage = TorrentStorage(geometry: content.geometry, layout: layout, isWritable: false)
            let wanted = TorrentContent.wanted(content.metainfo, content.files)
            guard let present = try? await storage.prepare(), !zip(wanted, present).contains(where: { $0 && !$1 }) else {
                await end(.seedingDone(.filesMissing))
                return true
            }
            guard !isStopping else { return true }
            self.content?.storage = storage
            self.content?.path = path
            awaitsNewPath = false
            await content.storage.closeFiles()
        }
        emit(.metadata(state()))
        return true
    }

    /// The job as the client knows it now. For matching a restart with a session.
    var canAttach: Bool { phase == .seeding && !isAttached }

    func setSeeding(_ active: Bool) async {
        seedingAllowed = active
        if !active, phase == .seeding { await end(.seedingDone(.byOwner)) }
    }

    /// Reading for an upload failed.
    func uploadFailed(_ error: StorageError) {
        guard phase == .seeding else {
            if phase == .downloading { Task { await self.end(self.end(for: error)) } }
            return
        }
        // Between `finished` and `attach`, post-processing may be moving the files.
        guard isAttached else {
            awaitsNewPath = true
            return
        }
        Task {
            var isThere = false
            if error.isMissing, let content, let found = try? await content.storage.found() {
                isThere = !zip(TorrentContent.wanted(content.metainfo, content.files), found).contains { $0 && !$1 }
            }
            // It has become shorter.
            await self.end(.seedingDone(isThere ? .damaged : .filesMissing))
        }
    }

    // MARK: Selection

    func select(_ files: [TorrentFile]) async {
        // During a check it is taken at once.
        let isLate = phase == .preparing ? await turn() : false
        defer { if isLate { nextCommand() } }
        guard var content, !content.isFinished, [.downloading, .checking].contains(phase), files.count == content.files.count,
              files.contains(where: \.wanted)
        else { return }
        var selection = content.files
        for index in selection.indices {
            selection[index].wanted = files[index].wanted
            selection[index].priority = min(max(files[index].priority, -1), 1)
        }
        let dropped = content.select(selection)
        self.content = content
        for peer in peers.values {
            for block in Array(peer.requests.keys) where dropped.contains(block.piece) {
                peer.drop(block)
                send(.cancel(block), to: peer)
            }
        }
        do {
            try await content.storage.setWanted(TorrentContent.wanted(content.metainfo, selection), keeping: content.completeFiles)
        } catch {
            return await end(end(for: error))
        }
        updateOrder()
        guard !isStopping, phase == .downloading else { return }
        emit(.metadata(state()))
        for peer in peers.values where peer.isReady { updateInterest(peer) }
        if self.content?.picker.isComplete == true { finishDownload() }
    }

    // MARK: Settings

    func apply(_ limits: SessionLimits, seedPolicy: SeedPolicy) {
        self.limits = limits
        settingsSeedPolicy = seedPolicy
        let excess = peers.count - limits.maximumPeers
        if excess > 0 { for peer in peers.values.sorted(by: { $0.downloaded < $1.downloaded }).prefix(excess) { disconnect(peer, .useless) } }
        if isNetworking { rechoke(now) }
    }

    func apply(_ options: TorrentOptions) {
        let isNews = self.options.superSeeding != options.superSeeding
        self.options = options
        updateOrder()
        updateSuperSeeding()
        // The queue may have taken an older report for the end of super-seeding.
        if isNews, !isStopping { emit(.metadata(state())) }
    }

    func warn(_ error: EngineError) { emit(.warning(.media(error.message()))) }

    // MARK: Saving

    /// Before the Mac sleeps. The work is done on the queue of the files; this session goes on meanwhile.
    func checkpoint() async {
        guard content != nil, !isStopping, !isCheckUnfinished, [.downloading, .finishing, .seeding].contains(phase) else { return }
        await save()
    }

    /// Files first, then the record, so that it never promises pieces a crash could lose.
    func save(needsCheck: Bool = false) async {
        guard let record = record(needsCheck: needsCheck), let content else { return }
        let error = await content.storage.checkpoint(record, for: infoHash, in: services.files)
        if let error, !isStopping { await end(end(for: error)) }
    }

    func record(needsCheck: Bool = false) -> TorrentResume? {
        guard let content else { return nil }
        var addresses = known.filter { $0.value.hasConnected }.map(\.key)
        addresses += known.filter { !$0.value.hasConnected && $0.value.failures == 0 }.map(\.key)
        return TorrentResume(
            infoHash: infoHash.hex, jobID: job.id, pieces: content.picker.verified.data, needsCheck: needsCheck, path: content.path,
            isComplete: content.isFinished, files: content.files.enumerated().map { TorrentResume.File(wanted: $1.wanted, priority: $1.priority, path: $1.path, formerPath: formerPaths[$0]) },
            uploaded: uploaded, downloaded: downloaded, seededSeconds: seededSeconds,
            peers: addresses.prefix(TorrentResume.maximumPeers).map(\.description), move: pendingMove, formerPlace: formerPlace)
    }

    // MARK: Ending

    /// What a disk error means for the job.
    private func end(for error: StorageError) -> End {
        if error.isObstructed { return .fail(.unsafePath) }
        if error.isFull {
            let needed = content.map { $0.wantedTotal - $0.received } ?? 0
            return .enginePause(.diskFull(needed: needed, available: 0))
        }
        if error.isMissing { return .fail(.filesMissing) }
        if error.code == EACCES || error.code == EPERM || error.code == EROFS {
            return .fail(.permissionDenied(path: job.destinationDirectory))
        }
        return .fail(.diskError(errno: error.code))
    }

    private func checkedEnd(for error: StorageError) -> End {
        isComplete && error.isMissing ? .seedingDone(.filesMissing) : end(for: error)
    }

    func diskFailed(_ error: StorageError) { Task { await self.end(self.end(for: error)) } }

    /// Winds everything down. Returns when the trackers know, or after about 3 seconds. A second
    /// call waits for the first.
    func end(_ end: End) async {
        guard !isStopping else { return await ended() }
        isStopping = true
        phase = .stopping
        ticker?.cancel()
        let completed = completing.compactMapValues { announces[$0] }
        for (id, task) in announces where !completing.values.contains(id) { task.cancel() }
        announces = [:]
        for source in activeSources { source.stop(identity) }
        activeSources = []
        disconnectAll()
        handlers = []
        for command in waiting { command() }
        waiting = []
        isCatchingUp = false
        await endRelocation()

        if case .success(let path)? = await finishing?.value, !isComplete {
            // Ended while the files got their names. The next start says that they are complete.
            content?.path = path
            content?.isFinished = true
        }

        if case .seedingDone(let reason) = end { seedingState = .stopped(reason) }
        var deletes = false
        if case .cancel(let deleteFiles) = end { deletes = deleteFiles && !isComplete }
        if let content {
            if deletes {
                await content.storage.deletePartial()
                services.files.deleteResume(infoHash)
            } else if !isCheckUnfinished {
                // Pieces being written now count too; their results arrive before this returns.
                await content.storage.settle()
                await save()
            }
            await content.storage.closeFiles()
            await hashWork.saving?.value
        }

        let resume = resumeState()
        switch end {
        case .pause:
            emit(.metadata(state()))
            emit(.paused(resume))
        case .enginePause(let reason):
            emit(.metadata(state()))
            emit(.warning(.pausing(reason)))
            emit(.paused(resume))
        case .cancel: break
        case .fail(let error):
            if isComplete || job.status == .completed {
                // The download itself is done; only the seeding is over.
                seedingState = .stopped(.filesMissing)
                warn(error)
                emit(.metadata(state()))
            } else {
                emit(.metadata(state()))
                emit(.failed(error, content == nil ? nil : resume))
            }
        case .seedingDone(let reason):
            if reason == .filesMissing { warn(.filesMissing) }
            emit(.metadata(state()))
        }
        // Before the stream ends: whoever reads it may start the job again at once.
        services.writeCache.report(job.id, 0)
        onStop()
        output?.finish()
        output = nil

        await sayGoodbye(after: completed)
        hasEnded = true
        onEnd(self)
        for waiter in endWaiters { waiter.resume() }
        endWaiters = []
    }

    func ended() async {
        guard !hasEnded else { return }
        await withCheckedContinuation { endWaiters.append($0) }
    }

    /// Torrents keep their own record; this only carries the byte counts that the queue shows.
    private func resumeState() -> ResumeState {
        let total = content?.wantedTotal ?? 0
        return ResumeState(jobID: job.id, partPath: content?.path ?? "", total: content == nil ? nil : total,
                           segments: [Segment(start: 0, end: total, cursor: content?.received ?? 0)])
    }

    #if DEBUG
    /// For tests: stops as a killed process would, without saving or telling anyone.
    func abandon() async {
        guard !isStopping else { return }
        isStopping = true
        phase = .stopping
        ticker?.cancel()
        for task in announces.values { task.cancel() }
        disconnectAll()
        await content?.storage.closeFiles()
        services.writeCache.report(job.id, 0)
        onStop()
        output?.finish()
        output = nil
        hasEnded = true
        onEnd(self)
        for waiter in endWaiters { waiter.resume() }
        endWaiters = []
    }
    #endif
}

extension TorrentProgress.TrackerRow {
    var sourceState: SourceState {
        switch status {
        case .notContacted, .announcing: .unknown
        case .working: .ok
        case .failed(let message): .dead(reason: message)
        }
    }
}

extension TorrentStorage {
    /// With the sizes and times of finished files.
    func stamped(_ resume: TorrentResume) -> TorrentResume {
        guard resume.isComplete, let stamps = try? stamps() else { return resume }
        var resume = resume
        for (index, stamp) in zip(resume.files.indices, zip(geometry.files, stamps).filter { !$0.0.isPadding }.map(\.1)) { resume.files[index].stamp = stamp }
        return resume
    }

    /// Makes the files durable and then saves the record that describes them.
    func checkpoint(_ resume: TorrentResume, for hash: InfoHash, in files: TorrentFiles) -> StorageError? {
        do { try sync() } catch { return error }
        // Not being able to save progress must not stop a download; the files can be checked instead.
        try? files.saveResume(stamped(resume), for: hash)
        return nil
    }
}
