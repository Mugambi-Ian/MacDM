import Foundation
import MacDMModels
import Synchronization

/// What the torrent client needs from the app.
public struct TorrentEnvironment: Sendable {
    public var paths: AppPaths
    public var settings: @Sendable () -> Settings
    public var clock: any Clock<Duration>
    public var network: NetworkPolicy
    /// Adjusts the session used for HTTP trackers. Tests add the loopback guard.
    public var configureSession: @Sendable (URLSessionConfiguration) -> Void
    /// The HTTP engine's global bucket, so that both kinds of download share one limit. nil: the
    /// client keeps its own, set with `setLimits`.
    public var sharedDownloadLimiter: (any TransferLimiting)?

    /// Fetches from web seeds. nil: they are not used.
    public var webSeeds: (any WebSeedFetching)?

    /// `SecretKey.proxyPassword`, for `Settings.torrentUseProxy`.
    public var proxyPassword: @Sendable () -> String? = { nil }
    /// Fetches the blocklist from the owner's address, at most so many bytes. nil: it is not refreshed.
    public var fetchBlocklist: (@Sendable (_ url: URL, _ limit: Int) async throws -> Data)?

    // Where later features plug in.
    var date: @Sendable () -> Date = { .now }
    var writeCacheLimit = WriteCache.limit
    var extensions: [@Sendable () -> any PeerExtension]
    var metadataFetcher: (@Sendable () -> any MetadataFetching)? = { MetadataExchange() }
    /// nil: no DHT, whatever the settings say.
    var dht: DHTConfiguration? = DHTConfiguration()
    /// How local discovery reaches the network. nil: real multicast, or no discovery at all when
    /// `network` knows only this Mac.
    var multicast: (@Sendable () -> any MulticastChannel)?
    /// In addition to the DHT and local discovery.
    var peerSources: [any PeerSourcing] = []
    var capabilities: PeerCapabilities = [.extensionProtocol, .dht, .fast, .version2]
    var strategy: @Sendable (Job) -> any PieceSelecting = { _ in RarestFirst() }
    /// nil: TCP.
    var connector: (any StreamConnecting)?
    /// nil: HTTP and UDP.
    var tracker: (any TrackerAnnouncing)?
    /// Where the router is. nil: the real one, or none at all when `network` knows only this Mac.
    var forwarding: ForwardingNetwork?
    var moveFault: @Sendable (TorrentMover.Step) throws(StorageError) -> Void = { (_) throws(StorageError) in }
    /// This Mac's address on the IPv6 internet. nil: ask the system, unless `network` knows only this Mac.
    var ipv6: (@Sendable () -> PeerAddress?)?

    public init(paths: AppPaths, settings: @escaping @Sendable () -> Settings, network: NetworkPolicy,
                clock: any Clock<Duration> = ContinuousClock(),
                configureSession: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in },
                sharedDownloadLimiter: (any TransferLimiting)? = nil) {
        self.paths = paths
        self.settings = settings
        self.network = network
        self.clock = clock
        self.configureSession = configureSession
        self.sharedDownloadLimiter = sharedDownloadLimiter
        let punchLimiter = HolePunchLimiter()
        // Their order decides their message ids. Private torrents have neither.
        extensions = [{ HolePunch(limiter: punchLimiter) { settings().torrentUTPEnabled } }, { PeerExchange { settings().torrentPEXEnabled } }]
    }
}

/// MacDM's BitTorrent client (spec/13).
public final class TorrentClient: TorrentDownloading {
    private struct Entry {
        let session: TorrentSession
        /// Grows when the metadata of a magnet link shows a second hash.
        var hashes: InfoHash
        let download: TokenBucket
        let upload: TokenBucket
        var options: TorrentOptions
        var partialPath: String?
    }

    private struct State {
        var entries: [Job.ID: Entry] = [:]
        /// Sessions that are saying goodbye to their trackers.
        var ending: [Job.ID: TorrentSession] = [:]
        var jobLimits: [Job.ID: Int64] = [:]
        var port: PortStatus
        var isShutDown = false
        var hasWarnedAboutPort = false
        /// What the sessions were last told.
        var lastProxy: TorrentProxy
    }

    let environment: TorrentEnvironment
    private let time: TimeSource
    let files: TorrentFiles
    private let budget: ConnectionBudget
    private let globalDownload: TokenBucket
    private let globalUpload: TokenBucket
    private let dialer: PeerDialer
    private let tracker: ProxiedTracker
    private let proxy: ProxyGate
    let blocklist: BlocklistKeeper
    private let bans: BanList
    private let statistics: StatisticsKeeper
    let writeCache: WriteCache
    private let state: Mutex<State>
    private let listener: PeerListener
    private let forwarder: PortForwarder
    /// The UDP side of the torrent port. Closed until a handler registers.
    let udp: UDPPort
    let dht: DHTService?
    let utp: UTPService
    let localDiscovery: LocalDiscovery?
    let external: ExternalAddresses

    public init(environment: TorrentEnvironment) {
        var environment = environment
        let time = TimeSource.make(environment.clock)
        let route = RouteBox()
        // From here on, everybody sees what the proxy leaves of the settings.
        let proxy = ProxyGate(settings: environment.settings, password: environment.proxyPassword)
        self.proxy = proxy
        environment.settings = { proxy.effectiveSettings }
        let settings = environment.settings()
        // Like everything else, not around a proxy that cannot be used.
        let fetch = environment.fetchBlocklist.map { fetch in
            { @Sendable (url: URL, limit: Int) async throws -> Data in
                guard proxy.current != .unusable else { throw BlocklistError.notReachable }
                return try await fetch(url, limit)
            }
        }
        let blocklist = BlocklistKeeper(paths: environment.paths, time: time, now: environment.date, fetch: fetch,
                                        isEnabled: settings.torrentBlocklistEnabled) { route.client.withLock { $0.value }?.blocklistChanged() }
        self.blocklist = blocklist
        bans = BanList(file: environment.paths.dataDirectory.appending(path: "torrent-bans.json", directoryHint: .notDirectory), now: environment.date)
        writeCache = WriteCache(limit: environment.writeCacheLimit)
        statistics = StatisticsKeeper(paths: environment.paths, time: time, now: environment.date)
        environment.network.allowsPeer = { [allowsPeer = environment.network.allowsPeer] in allowsPeer($0) && !blocklist.blocks($0) }
        environment.network.judgesPeers = { blocklist.isDecided }
        environment.network.allowsDatagrams = { [allows = environment.network.allowsDatagrams] in allows() && proxy.current.allowsDirectPeers }
        self.environment = environment
        let settled = environment
        self.time = time
        files = TorrentFiles(paths: environment.paths)
        budget = ConnectionBudget(maximum: settings.torrentMaxPeersTotal)
        globalDownload = TokenBucket(time: time)
        globalUpload = TokenBucket(rate: settings.torrentUploadLimit, time: time)
        let networkQueue = DispatchQueue(label: "local.macdm.torrent.network")
        let encryption: @Sendable () -> TorrentEncryption = { settled.settings().torrentEncryption }
        tracker = ProxiedTracker(gate: proxy) { [userAgent = settings.userAgent] in
            settled.tracker ?? TrackerClient(session: settled.configureSession, policy: settled.network, time: time, userAgent: userAgent, proxy: $0)
        }
        state = Mutex(State(port: PortStatus(configured: Self.port(settings)), lastProxy: proxy.current))
        let udp = UDPPort(policy: environment.network)
        self.udp = udp
        let external = ExternalAddresses()
        self.external = external
        dht = environment.dht.map {
            DHTService(configuration: $0, policy: environment.network, time: time, udp: udp,
                       file: environment.paths.dataDirectory.appending(path: "dht.dat", directoryHint: .notDirectory),
                       isEnabled: settings.torrentDHTEnabled, port: Self.port(settings), external: external)
        }
        localDiscovery = (environment.multicast?() ?? LiveMulticast(policy: environment.network)).map {
            LocalDiscovery(channel: $0, policy: environment.network, time: time, isEnabled: settings.torrentLSDEnabled)
        }
        let listener = PeerListener(policy: environment.network, time: time, networkQueue: networkQueue, encryption: encryption, torrents: {
            route.client.withLock { $0.value }?.wireHashes ?? []
        }) { hash, stream, handshake in
            route.client.withLock { $0.value }?.route(hash, stream, handshake) ?? false
        }
        self.listener = listener
        let utp = UTPService(udp: udp, policy: environment.network, time: time) { stream in listener.post { $0.accept(stream) } }
        self.utp = utp
        dialer = PeerDialer(connector: ProxiedConnector(
            direct: environment.connector ?? TCPConnector(policy: environment.network, queue: networkQueue), policy: environment.network, queue: networkQueue, gate: proxy), time: time,
                            encryption: encryption, utp: { settled.settings().torrentUTPEnabled ? utp : nil })
        forwarder = PortForwarder(network: environment.forwarding ?? (environment.network.loopbackOnly ? nil : .live), time: time) { external in
            route.client.withLock { $0.value }?.routerMapped(external)
        }
        route.client.withLock { $0.value = self }
        // Its weekly refresh does not wait for the first torrent.
        if settings.torrentBlocklistEnabled { Task { [weak self] in await self?.applyBlocklist() } }
    }

    /// Lets the listener, which the client owns, find the client.
    private final class RouteBox: Sendable {
        struct Weak { weak var value: TorrentClient? }
        let client = Mutex(Weak())
    }

    private static func port(_ settings: Settings) -> UInt16 { UInt16(exactly: settings.torrentPort) ?? 0 }

    // MARK: TorrentDownloading

    public func inspect(_ input: TorrentInput) async throws -> TorrentPreview {
        switch input {
        case .file(let data):
            let metainfo = try Metainfo(torrentFile: data)
            do { try files.saveMetainfo(data, for: metainfo.infoHash) } catch {
                throw EngineError.diskError(errno: (error as? POSIXError)?.code.rawValue ?? EIO)
            }
            let state = metainfo.state()
            return TorrentPreview(name: metainfo.name, sourceURL: files.metainfoURL(metainfo.infoHash), totalBytes: state.wantedBytes, state: state)
        case .magnet(let text):
            let link = try MagnetLink(text)
            let uri = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: uri) else { throw EngineError.invalidTorrent("magnet link") }
            return TorrentPreview(name: link.displayName ?? link.infoHash.hex, sourceURL: url, totalBytes: nil, state: link.state(uri: uri))
        }
    }

    public func start(_ job: Job, resume: Bool) -> AsyncStream<JobEvent> {
        let (stream, output) = AsyncStream<JobEvent>.makeStream()
        func refuse(_ error: EngineError) -> AsyncStream<JobEvent> {
            output.yield(.failed(error, nil))
            output.finish()
            return stream
        }
        guard let hash = job.torrent.flatMap({ InfoHash($0) }) else {
            return refuse(.invalidTorrent("The job has no info-hash."))
        }
        let settings = environment.settings()
        let download = TokenBucket(time: time)
        let options = (job.torrent?.options ?? TorrentOptions()).normalised
        let upload = TokenBucket(rate: options.uploadLimit, time: time)
        let limits = self.limits(settings, options, download, upload)

        enum Outcome { case start(TorrentSession, previous: TorrentSession?), attach(TorrentSession), refuse(EngineError) }
        let outcome: Outcome = state.withLock { state in
            guard !state.isShutDown else { return .refuse(.jobAlreadyRunning) }
            if let entry = state.entries[job.id] { return job.status == .completed ? .attach(entry.session) : .refuse(.jobAlreadyRunning) }
            guard !state.entries.values.contains(where: { $0.hashes.overlaps(hash) }) else { return .refuse(.jobAlreadyRunning) }
            download.setRate(state.jobLimits[job.id] ?? job.speedLimit)
            let session = makeSession(job, hash, resume, settings, limits, output)
            state.entries[job.id] = Entry(session: session, hashes: hash, download: download, upload: upload, options: options)
            return .start(session, previous: state.ending[job.id])
        }
        switch outcome {
        case .refuse(let error): return refuse(error)
        case .start(let session, let previous):
            statistics.torrentStarted()
            Task {
                // Its last words must not reach the trackers after our first.
                await previous?.ended()
                await session.run()
            }
        case .attach(let session):
            Task {
                if await session.attach(job, output) { return }
                // It is ending on its own: seed with a new session, which decides from what was saved.
                await session.end(.pause)
                for await event in start(job, resume: resume) { output.yield(event) }
                output.finish()
            }
        }
        return stream
    }

    public func pause(_ id: Job.ID) async { await session(id)?.end(.pause) }

    public func cancel(_ id: Job.ID, deleteFiles: Bool) async {
        if let session = session(id) { return await session.end(.cancel(deleteFiles: deleteFiles)) }
        await state.withLock { $0.ending[id] }?.ended()
        guard deleteFiles, let resume = files.allResumes().first(where: { $0.jobID == id }), let digest = Digest20(hex: resume.infoHash)
        else { return }
        let hash = InfoHash(v1: digest)
        if !resume.isComplete, resume.path.hasSuffix(FileName.partSuffix), let data = files.loadMetainfo(hash),
           let metainfo = try? Metainfo(torrentFile: data, isStored: true) {
            let layout = FileLayout(path: resume.path, metainfo: metainfo, files: TorrentContent.selection(metainfo, saved: resume.merged(metainfo.state().files)))
            let storage = TorrentStorage(geometry: PieceGeometry(metainfo), layout: layout, isWritable: true)
            await storage.deletePartial()
            await storage.closeFiles()
        }
        files.deleteResume(hash)
    }

    public func setFileSelection(_ id: Job.ID, _ files: [TorrentFile]) async { await session(id)?.select(files) }
    public func setSeeding(_ id: Job.ID, active: Bool) async { await session(id)?.setSeeding(active) }

    public func recheck(_ id: Job.ID) async {
        if let session = session(id) {
            // Runs on: progress is in the events and the snapshot, and pause or cancel stop it.
            session.post { $0.requestCheck() }
            return
        }
        guard var resume = files.allResumes().first(where: { $0.jobID == id }), let digest = Digest20(hex: resume.infoHash) else { return }
        resume.needsCheck = true
        try? files.saveResume(resume, for: InfoHash(v1: digest))
        // Started meanwhile, perhaps with the record as it was.
        session(id)?.post { $0.requestCheck() }
    }

    public func cancelRecheck(_ id: Job.ID) async { await session(id)?.cancelCheck() }

    public func reannounce(_ id: Job.ID) async { await session(id)?.reannounce() }

    public func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]] {
        guard let session = session(id) else { throw .notActive }
        return try await session.setTrackers(tiers)
    }

    public func trackerAddresses(_ id: Job.ID) async -> [[String]]? { await session(id)?.schedule.addresses }
    public func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress? { await session(id)?.snapshot() }

    public func settingsDidChange() async {
        // The password may be another one.
        proxy.refresh()
        let way = proxy.current
        let isRedirected = state.withLock { state in
            defer { state.lastProxy = way }
            return state.lastProxy != way
        }
        tracker.proxyChanged()
        let settings = environment.settings()
        await applyBlocklist()
        budget.setMaximum(settings.torrentMaxPeersTotal)
        globalUpload.setRate(settings.torrentUploadLimit)
        await dht?.apply(isEnabled: settings.torrentDHTEnabled, port: Self.port(settings))
        await localDiscovery?.apply(isEnabled: settings.torrentLSDEnabled)
        let (entries, before) = state.withLock { state in
            let before = state.port
            state.port.configured = Self.port(settings)
            return (Array(state.entries.values), before)
        }
        for entry in entries { await entry.session.apply(limits(settings, entry), seedPolicy: settings.torrentSeedPolicy) }
        if isRedirected { for entry in entries { entry.session.post { $0.proxyChanged() } } }
        // The listener and the router's mapping outlive the last torrent.
        guard !entries.isEmpty || before.listening != nil else { return }
        let now = await preparePort()
        if now.announced != before.announced { for entry in entries { entry.session.post { $0.announcedPortChanged() } } }
    }

    public func shutDown() async {
        let sessions = state.withLock { state in
            state.isShutDown = true
            return state.entries.values.map(\.session) + state.ending.values
        }
        // At the same time as the goodbyes: each may take 3 seconds.
        async let removal: Void = forwarder.stop()
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await session.end(.pause) } }
        }
        await blocklist.stop()
        await listener.stop()
        await utp.shutDown()
        await statistics.save()
        await dht?.shutDown()
        await localDiscovery?.shutDown()
        await removal
    }

    /// Saves what every torrent has, all at the same time. A torrent that is saving already is waited for.
    public func checkpoint() async {
        async let totals: Void = statistics.save()
        let sessions = state.withLock { $0.entries.values.map(\.session) }
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await session.checkpoint() } }
        }
        await totals
    }

    // MARK: Beyond the protocol

    /// Whether the router forwards the torrent port, for Settings.
    public var portForwardingStatus: PortForwardingStatus { forwarder.status }

    /// Call when the network path has changed and after the Mac wakes: the router is asked again.
    public func networkDidChange() async {
        await dht?.networkDidChange()
        await localDiscovery?.networkDidChange()
        await forwarder.networkChanged()
    }

    /// Bytes per second; nil means none. Like `Downloading.setLimits`. `global` has no effect when
    /// the environment brings a shared limiter.
    public func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async {
        globalDownload.setRate(global)
        state.withLock { state in
            state.jobLimits = perJob
            for (id, entry) in state.entries { entry.download.setRate(perJob[id]) }
        }
    }

    // MARK: Statistics

    /// Of this session and of all time.
    public func torrentStatistics() async -> TorrentStatistics { await statistics.current() }
    /// Both start again from zero.
    public func resetTorrentStatistics() async { await statistics.reset() }
    public func countAdded(_ torrents: Int) async { statistics.added(torrents) }

    // MARK: Blocklist and bans

    private func applyBlocklist() async {
        let settings = environment.settings()
        await blocklist.apply(isEnabled: settings.torrentBlocklistEnabled, address: settings.torrentBlocklistURL)
    }

    /// Connections to addresses that are on the list now are closed.
    private func blocklistChanged() {
        for session in state.withLock({ $0.entries.values.map(\.session) }) { session.post { [policy = environment.network] in $0.dropPeers(unless: policy.allowsPeer, forgetsThem: policy.judgesPeers()) } }
    }

    public func blocklistStatus() async -> BlocklistStatus { await blocklist.status }
    /// Checks and copies the file, which takes the place of the list before it.
    public func importBlocklist(_ file: URL) async throws(BlocklistError) { try await blocklist.importList(file) }
    /// From `Settings.torrentBlocklistURL`, now.
    public func refreshBlocklist() async throws(BlocklistError) {
        await applyBlocklist()
        try await blocklist.refresh()
    }
    public func removeBlocklist() async { await blocklist.remove() }

    /// "Ban Peer": closes its connections in every torrent and lets it into none until `unban`, also
    /// after a restart. It is in `bannedPeers()` from then on, without the port: another port of the same
    /// address is the same peer, except on this Mac. `address` and `port` as in `TorrentProgress.PeerRow.address`.
    public func banPeer(_ address: String, port: Int) async throws(PeerCommandError) {
        guard let key = PeerAddress(entered: address, port: port)?.banKey else { throw .invalidAddress }
        bans.insertForOwner(key)
        for session in state.withLock({ $0.entries.values.map(\.session) }) { await session.expel(key) }
        await bans.save()
    }

    /// "Add Peer…": connects to an address the owner knows, as soon as there is room for another peer.
    /// Returns before it is known whether anybody answers there.
    public func addPeer(_ id: Job.ID, _ address: String, port: Int) async throws(PeerCommandError) {
        guard let peer = PeerAddress(entered: address, port: port) else { throw .invalidAddress }
        guard !blocklist.blocks(peer) else { throw .isBlocked }
        guard environment.network.allowsPeer(peer) else { throw .invalidAddress }
        guard !bans.contains(peer.banKey) else { throw .isBanned }
        guard let session = session(id) else { throw .notActive }
        try await session.addPeer(peer)
    }

    /// Of all torrents: those of the owner, and those that sent wrong data since MacDM was opened. The latest first.
    public func bannedPeers() async -> [BannedPeer] { bans.all }

    /// `address`: as in the list.
    public func unban(_ address: String) async {
        guard let key = bans.remove(address) else { return }
        for session in state.withLock({ $0.entries.values.map(\.session) }) { session.post { $0.forgive(key) } }
        await bans.save()
    }

    // MARK: Sessions

    func session(_ id: Job.ID) -> TorrentSession? { state.withLock { $0.entries[id]?.session } }
    func ending(_ id: Job.ID) -> TorrentSession? { state.withLock { $0.ending[id] } }
    var portStatus: PortStatus { state.withLock { $0.port } }
    var connectionCount: Int { budget.total }
    var activeIDs: [Job.ID] { state.withLock { Array($0.entries.keys) } }

    private func limits(_ settings: Settings, _ entry: Entry) -> SessionLimits {
        limits(settings, entry.options, entry.download, entry.upload)
    }

    /// What the torrent says comes before what the settings say.
    private func limits(_ settings: Settings, _ options: TorrentOptions, _ download: TokenBucket, _ upload: TokenBucket) -> SessionLimits {
        SessionLimits(download: options.ignoresGlobalLimits ? [download] : [environment.sharedDownloadLimiter ?? globalDownload, download],
                      upload: options.ignoresGlobalLimits ? [upload] : [globalUpload, upload],
                      maximumPeers: max(1, options.maximumPeers ?? settings.torrentMaxPeersPerTorrent),
                      uploadSlots: max(1, options.uploadSlots ?? settings.torrentUploadSlots))
    }

    public func setOptions(_ id: Job.ID, _ options: TorrentOptions) async {
        let options = options.normalised
        let entry = state.withLock { state in
            state.entries[id]?.options = options
            return state.entries[id]
        }
        guard let entry else { return }
        entry.upload.setRate(options.uploadLimit)
        let settings = environment.settings()
        await entry.session.apply(limits(settings, entry), seedPolicy: settings.torrentSeedPolicy)
        await entry.session.apply(options)
    }

    private func makeSession(_ job: Job, _ hash: InfoHash, _ resume: Bool, _ settings: Settings, _ limits: SessionLimits,
                             _ output: AsyncStream<JobEvent>.Continuation) -> TorrentSession {
        let own: [(any PeerSourcing)?] = [dht, localDiscovery]
        let isLoopbackOnly = environment.network.loopbackOnly
        let address = environment.ipv6 ?? { isLoopbackOnly ? nil : InternetAddress.ipv6() }
        // It is what the proxy hides.
        let ipv6: @Sendable () -> PeerAddress? = { [proxy] in proxy.current.allowsDirectPeers ? address() : nil }
        let services = TorrentServices(
            time: time, files: files, budget: budget, dialer: dialer, tracker: tracker,
            preparePort: { [weak self] in await self?.preparePort() ?? PortStatus(configured: 0) },
            port: { [weak self] in self?.portStatus ?? PortStatus(configured: 0) },
            isPathInUse: { [weak self] path, id in self?.claim(path, for: id) == false },
            extensions: environment.extensions, metadataFetcher: environment.metadataFetcher, peerSources: own.compactMap { $0 } + environment.peerSources,
            external: external, ipv6: ipv6, webSeeds: environment.webSeeds,
            judgesPeers: environment.network.judgesPeers,
            allowsWebSeed: { [policy = environment.network, proxy] in proxy.current != .unusable && policy.allowsWebSeed($0) },
            refusesNearby: environment.network.refusesNearby,
            claimHashes: { [weak self] hash, id in self?.claim(hash, for: id) ?? false }, settings: environment.settings,
            bans: bans, statistics: statistics, writeCache: writeCache, moveFault: environment.moveFault)
        let id = job.id
        return TorrentSession(job: job, infoHash: hash, resume: resume, services: services, limits: limits,
                              seedPolicy: settings.torrentSeedPolicy, capabilities: environment.capabilities,
                              strategy: environment.strategy(job), output: output) { [weak self] session in
            // A later session of the same job may have taken the place already.
            self?.state.withLock { if $0.ending[id] === session { $0.ending[id] = nil } }
        } onStop: { [weak self] in
            self?.state.withLock { state in
                guard let entry = state.entries.removeValue(forKey: id) else { return }
                state.ending[id] = entry.session
                self?.statistics.torrentStopped()
            }
        }
    }

    /// Two torrents with the same name must not share a partial file. True when the path is now ours.
    private func claim(_ path: String, for id: Job.ID) -> Bool {
        state.withLock { state in
            guard !state.entries.contains(where: { $0.key != id && $0.value.partialPath == path }) else { return false }
            state.entries[id]?.partialPath = path
            return true
        }
    }

    /// Two jobs added by the two hashes of one hybrid torrent are found out here.
    private func claim(_ hash: InfoHash, for id: Job.ID) -> Bool {
        state.withLock { state in
            guard !state.entries.contains(where: { $0.key != id && $0.value.hashes.overlaps(hash) }) else { return false }
            state.entries[id]?.hashes = hash
            return true
        }
    }

    /// Every torrent a peer may ask for.
    private var wireHashes: [Digest20] { state.withLock { $0.entries.values.flatMap(\.hashes.wireHashes) } }

    private func route(_ hash: Digest20, _ stream: any ByteStream, _ handshake: PeerHandshake) -> Bool {
        guard let session = state.withLock({ $0.entries.values.first { $0.hashes.wireHashes.contains(hash) }?.session }) else { return false }
        session.post { $0.adopt(stream, handshake) }
        return true
    }

    /// Another external port than before, or none.
    func routerMapped(_ external: UInt16?) {
        let sessions = state.withLock { state in
            let before = state.port.announced
            state.port.mapped = external
            return state.port.announced == before ? [] : state.entries.values.map(\.session)
        }
        for session in sessions { session.post { $0.announcedPortChanged() } }
    }

    /// Opens or closes the listener as the settings say, and has the router forward its port.
    private func preparePort() async -> PortStatus {
        await applyBlocklist()
        let settings = environment.settings()
        var listening: UInt16?
        var isInUse = false
        if settings.torrentListenEnabled {
            await listener.listen(on: Self.port(settings))
            listening = await listener.port
            isInUse = await listener.isPortInUse
        } else {
            await listener.stop()
        }
        // Peers are told one port, so uTP uses the one of the listener.
        await utp.apply(isEnabled: settings.torrentUTPEnabled, accepts: listening != nil, port: listening ?? Self.port(settings))
        let (status, sessions) = state.withLock { state in
            let isNew = isInUse && !state.hasWarnedAboutPort
            state.hasWarnedAboutPort = isInUse
            state.port.listening = listening
            state.port.configured = Self.port(settings)
            return (state.port, isNew ? state.entries.values.map(\.session) : [])
        }
        for session in sessions { await session.warn(.portInUse(Int(status.configured))) }
        // As the settings are now: they may have changed while the listener opened.
        let latest = environment.settings()
        guard environment.network.allowsDatagrams() else {
            await forwarder.abandon()
            return portStatus
        }
        await forwarder.forward(latest.torrentPortForwarding && latest.torrentListenEnabled ? await listener.port : nil)
        return portStatus
    }
}
