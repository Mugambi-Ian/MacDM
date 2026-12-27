import Foundation
import MacDMEngine
import MacDMFeeds
import MacDMModels
import MacDMPost
import MacDMQueue
import MacDMStore
import MacDMTorrent
import Synchronization

/// The settings as last loaded. The engine and post-processor ask for them synchronously, which the
/// store, an actor, cannot answer.
final class SettingsSnapshot: Sendable {
    private let settings: Mutex<Settings>

    init(_ settings: Settings) { self.settings = Mutex(settings) }

    var value: Settings {
        get { settings.withLock { $0 } }
        set { settings.withLock { $0 = newValue } }
    }
}

/// The clocks of everything in the stack. Tests move them by hand.
struct StackTime: Sendable {
    var clock: any Clock<Duration> = ContinuousClock()
    var now: @Sendable () -> Date = { Date.now }
    var calendar: @Sendable () -> Calendar = { Calendar.current }
}

/// The real queue with everything under it, built once per launch. Every part shares the one set of
/// stores made here; nothing else in the app may make its own.
struct CoreStack: Sendable {
    let paths: AppPaths
    let jobs: FileJobStore
    let resume: FileResumeStore
    let settings: FileSettingsStore
    let secrets: any SecretStoring
    let hostProfiles: FileHostProfileStore
    let snapshot: SettingsSnapshot
    let engine: DownloadEngine
    let torrents: TorrentClient
    let torrentFiles: FileTorrentStore
    let post: PostProcessor
    let actions: any SystemActions
    let controller: QueueController
    let feeds: FeedController

    /// `feedConditions`: the live system events have one subscriber, so the feeds need their own.
    /// `time` moves the queue and the feeds, not the engine's timeouts. `torrentAccess` and
    /// `trackerSession`, which adjusts the session for HTTP trackers, concern the torrent client.
    init(paths: AppPaths, secrets: any SecretStoring, actions: any SystemActions, prompts: any OwnerPrompting,
         conditions: any SystemConditions, feedConditions: (any SystemConditions)? = nil,
         sessionFactory: SessionFactory = .live, time: StackTime = StackTime(),
         torrentAccess: TorrentAccess = .thisMacOnly,
         trackerSession: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }) {
        self.paths = paths
        self.secrets = secrets
        jobs = FileJobStore(paths: paths)
        resume = FileResumeStore(paths: paths)
        settings = FileSettingsStore(paths: paths)
        hostProfiles = FileHostProfileStore(paths: paths)
        let snapshot = SettingsSnapshot(Settings(paths: paths))
        self.snapshot = snapshot
        let engineEnvironment = EngineEnvironment(
            resumeStore: resume, secrets: secrets, hostProfiles: hostProfiles,
            settings: { EngineSettings(snapshot.value) }, sessionFactory: sessionFactory)
        engine = DownloadEngine(environment: engineEnvironment)
        let list = JobList()
        self.actions = actions
        var torrentEnvironment = TorrentEnvironment(
            paths: paths, settings: { snapshot.value }, network: torrentAccess.policy, configureSession: trackerSession)
        // An engine of its own that is never given speed limits: the torrent client counts these bytes
        // against its own, and limiting them twice would halve them.
        // It follows the proxy as torrents do, and fetches the blocklist too.
        let torrentEngine = DownloadEngine(environment: engineEnvironment.forTorrents { snapshot.value })
        torrentEnvironment.webSeeds = EngineWebSeeds(engine: torrentEngine)
        torrentEnvironment.fetchBlocklist = { try await EngineBlocklists(engine: torrentEngine).fetch($0, limit: $1) }
        torrentEnvironment.proxyPassword = { try? secrets.get(.proxyPassword) }
        torrents = TorrentClient(environment: torrentEnvironment)
        torrentFiles = FileTorrentStore(paths: paths)
        post = PostProcessor(environment: PostEnvironment(
            paths: paths, settings: { snapshot.value }, resumeStore: resume, secrets: secrets,
            allJobs: { await list.all() }, system: actions, prompt: prompts, tools: ToolLocator()))
        controller = QueueController(
            engine: engine, media: UnavailableMedia(),
            post: TorrentPostProcessor(base: post, settings: { snapshot.value }, system: actions), jobs: jobs, resume: resume, secrets: secrets,
            settings: settings, system: conditions, clock: time.clock, now: time.now, calendar: time.calendar,
            torrents: torrents, torrentFiles: torrentFiles, trash: { [actions] in try await actions.moveToTrash($0) })
        list.set(controller)
        feeds = FeedController(environment: FeedEnvironment(
            paths: paths, settings: settings, queue: controller, system: feedConditions ?? conditions,
            clock: time.clock, now: time.now))
    }

    /// A development data directory keeps its secrets to itself, away from the login keychain.
    static func secrets(paths: AppPaths) -> any SecretStoring {
        guard paths.dataDirectory == AppPaths.current(environment: [:]).dataDirectory else {
            return FileSecretStore(paths: paths)
        }
        return (try? SecretStores.forCurrentProcess(paths: paths)) ?? FileSecretStore(paths: paths)
    }

    /// The post-processor reads the list of the queue that owns it.
    private final class JobList: Sendable {
        private struct Reference { weak var controller: QueueController? }
        private let reference = Mutex(Reference())

        func set(_ controller: QueueController) { reference.withLock { $0.controller = controller } }

        func all() async -> [Job] {
            let controller = reference.withLock { $0.controller }
            return await controller?.allJobs() ?? []
        }
    }
}
