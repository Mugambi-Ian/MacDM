import Foundation

/// The owner's settings (spec/02 section 3), stored in `settings.json`.
/// Keys this build does not know are kept and written back.
public struct Settings: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    /// `~/Downloads`. On first launch use `AppPaths.defaultDownloadDirectory` instead, which
    /// respects a development data directory.
    public static var standardDownloadDirectory: String { URL.downloadsDirectory.path(percentEncoded: false).trimmingTrailingSlash }

    /// Video, music, archives, and apps, plus `pdf`; `iso` is already an archive.
    public static let standardCaptureExtensions: [String] =
        [Category.video, .music, .archives, .apps].flatMap(\.extensions) + ["pdf"]

    // MARK: General
    /// Absolute path.
    public var downloadDirectory: String = Settings.standardDownloadDirectory
    public var duplicatePolicy: DuplicatePolicy = .number
    public var sortIntoCategoryFolders: Bool = false
    public var compactRows: Bool = false
    public var launchAtLogin: Bool = false
    /// Off until the owner turns it on: once a day MacDM asks where its releases are published
    /// whether there is a newer one (spec/05 section 16).
    public var checkForUpdates: Bool = false
    public var showMenuBarItem: Bool = true
    public var showSpeedInMenuBar: Bool = false
    public var keepRunningWhenWindowCloses: Bool = true
    /// 0: keep completed downloads for ever.
    public var removeCompletedAfterDays: Int = 0
    /// Cleared by "Don't ask again" in the quit alert.
    public var confirmQuitWhileDownloading: Bool = true
    /// The Welcome window has been on screen once. It does not open by itself again.
    public var welcomeShown: Bool = false

    // MARK: Downloads
    public var defaultConnectionPolicy: ConnectionPolicy = .default
    /// 1...32.
    public var adaptiveStart: Int = 8
    /// The most connections an adaptive download may reach, 1...256. More than 32 are opened only
    /// where each step up to them has been seen to pay.
    public var adaptiveMaximum: Int = ConnectionPolicy.usualMaximum
    /// 0: unlimited.
    public var maxRunningJobs: Int = 3
    /// 0: unlimited.
    public var maxTotalConnections: Int = 0
    public var userAgent: String = "MacDM/1.0 (Macintosh)"
    /// Seconds.
    public var connectTimeout: Int = 15
    /// Seconds.
    public var readIdleTimeout: Int = 30
    /// Seconds.
    public var stallTimeout: Int = 120
    /// Empty: the system proxy. `http://`, `https://`, or `socks5://`; the password is `SecretKey.proxyPassword`.
    public var proxy: String = ""
    public var proxyBypass: [String] = []

    // MARK: Speed and schedule
    /// Bytes per second, 0: none.
    public var globalLimit: Int64 = 0
    /// Bytes per second, 0: none.
    public var defaultJobLimit: Int64 = 0
    /// The toolbar "tortoise" toggle.
    public var limitEnabled: Bool = false
    public var scheduleWindows: [ScheduleWindow] = []
    public var bandwidthWindows: [BandwidthWindow] = []
    public var preventSleepWhileDownloading: Bool = true
    /// Low Data Mode. Off: it asks apps to do less on their own, and a download is something the
    /// owner asked for.
    public var pauseOnConstrainedNetwork: Bool = false
    /// Personal hotspot, cellular.
    public var pauseOnExpensiveNetwork: Bool = false

    // MARK: Capture
    public var clipboardWatch: Bool = true
    public var clipboardAutoAdd: Bool = false
    /// Lowercase, no dot.
    public var captureExtensions: [String] = Settings.standardCaptureExtensions
    /// 0: any size.
    public var captureMinimumSize: Int64 = 5 * 1024 * 1024
    public var captureAPIEnabled: Bool = true
    public var captureAPIPort: Int = 47611
    /// If not empty, only these hosts.
    public var captureAllowedSites: [String] = []
    public var captureBlockedSites: [String] = []

    // MARK: Notifications
    public var notifyOnComplete: Bool = true
    public var notifyOnFailure: Bool = true
    public var notifyWhenAllDone: Bool = true
    public var playSound: Bool = false

    // MARK: Post-processing
    /// Applies only when a hash was supplied.
    public var verifyChecksums: Bool = true
    public var autoExtract: Bool = false
    public var afterExtract: AfterExtract = .keep
    public var afterEachDownload: AfterEach = .none
    /// One shot: goes back to `.none` after it fires.
    public var afterAllDownloads: AfterAll = .none
    public var postCommand: PostCommand = PostCommand()
    public var webhook: Webhook = Webhook()

    // MARK: Media
    /// Empty: find it automatically.
    public var ffmpegPath: String = ""
    /// 0: the highest.
    public var preferredVideoHeight: Int = 0
    public var mediaContainer: MediaContainer = .mp4

    // MARK: Feeds
    public var feeds: [Feed] = []

    // MARK: Torrents
    /// TCP listener and UDP (DHT) port.
    public var torrentPort: Int = 51413
    /// Accept incoming peer connections.
    public var torrentListenEnabled: Bool = true
    public var torrentMaxPeersPerTorrent: Int = 50
    public var torrentMaxPeersTotal: Int = 200
    public var torrentDHTEnabled: Bool = true
    public var torrentPEXEnabled: Bool = true
    /// Local peer discovery: finds peers on the same network by multicast (BEP 14).
    public var torrentLSDEnabled: Bool = true
    /// Bytes per second, 0: none.
    public var torrentUploadLimit: Int64 = 0
    /// Unchoked peers per torrent.
    public var torrentUploadSlots: Int = 4
    public var torrentSeedPolicy: SeedPolicy = .default
    public var torrentEncryption: TorrentEncryption = .prefer
    /// Peer connections over UDP that give way to other traffic, beside TCP.
    public var torrentUTPEnabled: Bool = true
    /// Ask the router to forward `torrentPort`. Only while `torrentListenEnabled` is on.
    public var torrentPortForwarding: Bool = true
    /// Torrents that download at the same time. 0: no limit. For all three.
    public var torrentMaxActiveDownloads: Int = 5
    public var torrentMaxActiveSeeds: Int = 10
    /// Downloading and seeding together.
    public var torrentMaxActive: Int = 15
    /// Torrents under 2 KiB/s for a minute do not count against these limits.
    public var torrentIgnoreSlow: Bool = true
    public var torrentPreallocation: TorrentPreallocation = .sparse
    /// Unfinished files of a torrent with several files end in `.part`.
    public var torrentPartSuffix: Bool = false
    /// `.torrent` files that appear here are added. Empty: off.
    public var torrentWatchFolder: String = ""
    /// Added files are deleted instead of being moved into the subfolder `Added`.
    public var torrentWatchFolderDeletes: Bool = false
    /// Uses the blocklist that was imported or fetched (`TorrentClient.importBlocklist`).
    public var torrentBlocklistEnabled: Bool = false
    /// Where a new blocklist is fetched from once a week. Empty: nowhere.
    public var torrentBlocklistURL: String = ""
    /// Torrents go through `proxy`, and nothing that would bypass it is used.
    public var torrentUseProxy: Bool = false

    public var schemaVersion: Int = Settings.currentSchemaVersion

    // MARK: Search
    /// Torrent search sources the owner added (spec/13 section 18). Their keys are in the secret store.
    public var searchSources: [SearchSource] = []

    /// Settings written by a newer build.
    public private(set) var unknownKeys: [String: JSONValue] = [:]

    public init() {}

    /// Defaults for a first launch.
    public init(paths: AppPaths) {
        downloadDirectory = paths.defaultDownloadDirectory.path(percentEncoded: false).trimmingTrailingSlash
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case downloadDirectory, duplicatePolicy, sortIntoCategoryFolders, compactRows, launchAtLogin, checkForUpdates,
            showMenuBarItem, showSpeedInMenuBar, keepRunningWhenWindowCloses, removeCompletedAfterDays,
            confirmQuitWhileDownloading, welcomeShown, defaultConnectionPolicy, adaptiveStart, adaptiveMaximum,
            maxRunningJobs, maxTotalConnections, userAgent, connectTimeout, readIdleTimeout, stallTimeout,
            proxy, proxyBypass, globalLimit, defaultJobLimit, limitEnabled, scheduleWindows, bandwidthWindows,
            preventSleepWhileDownloading, pauseOnConstrainedNetwork, pauseOnExpensiveNetwork, clipboardWatch,
            clipboardAutoAdd, captureExtensions, captureMinimumSize, captureAPIEnabled, captureAPIPort,
            captureAllowedSites, captureBlockedSites, notifyOnComplete, notifyOnFailure, notifyWhenAllDone,
            playSound, verifyChecksums, autoExtract, afterExtract, afterEachDownload, afterAllDownloads,
            postCommand, webhook, ffmpegPath, preferredVideoHeight, mediaContainer, feeds, torrentPort,
            torrentListenEnabled, torrentMaxPeersPerTorrent, torrentMaxPeersTotal, torrentDHTEnabled,
            torrentPEXEnabled, torrentLSDEnabled, torrentUploadLimit, torrentUploadSlots, torrentSeedPolicy,
            torrentEncryption, torrentUTPEnabled, torrentPortForwarding, schemaVersion
        case torrentMaxActiveDownloads, torrentMaxActiveSeeds, torrentMaxActive, torrentIgnoreSlow, torrentPreallocation,
            torrentPartSuffix, torrentWatchFolder, torrentWatchFolderDeletes, torrentBlocklistEnabled, torrentBlocklistURL, torrentUseProxy
        case searchSources
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.read(&downloadDirectory, .downloadDirectory)
        try c.read(&duplicatePolicy, .duplicatePolicy)
        try c.read(&sortIntoCategoryFolders, .sortIntoCategoryFolders)
        try c.read(&compactRows, .compactRows)
        try c.read(&launchAtLogin, .launchAtLogin)
        try c.read(&checkForUpdates, .checkForUpdates)
        try c.read(&showMenuBarItem, .showMenuBarItem)
        try c.read(&showSpeedInMenuBar, .showSpeedInMenuBar)
        try c.read(&keepRunningWhenWindowCloses, .keepRunningWhenWindowCloses)
        try c.read(&removeCompletedAfterDays, .removeCompletedAfterDays)
        try c.read(&confirmQuitWhileDownloading, .confirmQuitWhileDownloading)
        try c.read(&welcomeShown, .welcomeShown)
        try c.read(&defaultConnectionPolicy, .defaultConnectionPolicy)
        try c.read(&adaptiveStart, .adaptiveStart)
        try c.read(&adaptiveMaximum, .adaptiveMaximum)
        try c.read(&maxRunningJobs, .maxRunningJobs)
        try c.read(&maxTotalConnections, .maxTotalConnections)
        try c.read(&userAgent, .userAgent)
        try c.read(&connectTimeout, .connectTimeout)
        try c.read(&readIdleTimeout, .readIdleTimeout)
        try c.read(&stallTimeout, .stallTimeout)
        try c.read(&proxy, .proxy)
        try c.read(&proxyBypass, .proxyBypass)
        try c.read(&globalLimit, .globalLimit)
        try c.read(&defaultJobLimit, .defaultJobLimit)
        try c.read(&limitEnabled, .limitEnabled)
        try c.read(&scheduleWindows, .scheduleWindows)
        try c.read(&bandwidthWindows, .bandwidthWindows)
        try c.read(&preventSleepWhileDownloading, .preventSleepWhileDownloading)
        try c.read(&pauseOnConstrainedNetwork, .pauseOnConstrainedNetwork)
        try c.read(&pauseOnExpensiveNetwork, .pauseOnExpensiveNetwork)
        try c.read(&clipboardWatch, .clipboardWatch)
        try c.read(&clipboardAutoAdd, .clipboardAutoAdd)
        try c.read(&captureExtensions, .captureExtensions)
        try c.read(&captureMinimumSize, .captureMinimumSize)
        try c.read(&captureAPIEnabled, .captureAPIEnabled)
        try c.read(&captureAPIPort, .captureAPIPort)
        try c.read(&captureAllowedSites, .captureAllowedSites)
        try c.read(&captureBlockedSites, .captureBlockedSites)
        try c.read(&notifyOnComplete, .notifyOnComplete)
        try c.read(&notifyOnFailure, .notifyOnFailure)
        try c.read(&notifyWhenAllDone, .notifyWhenAllDone)
        try c.read(&playSound, .playSound)
        try c.read(&verifyChecksums, .verifyChecksums)
        try c.read(&autoExtract, .autoExtract)
        try c.read(&afterExtract, .afterExtract)
        try c.read(&afterEachDownload, .afterEachDownload)
        try c.read(&afterAllDownloads, .afterAllDownloads)
        try c.read(&postCommand, .postCommand)
        try c.read(&webhook, .webhook)
        try c.read(&ffmpegPath, .ffmpegPath)
        try c.read(&preferredVideoHeight, .preferredVideoHeight)
        try c.read(&mediaContainer, .mediaContainer)
        try c.read(&feeds, .feeds)
        try c.read(&torrentPort, .torrentPort)
        try c.read(&torrentListenEnabled, .torrentListenEnabled)
        try c.read(&torrentMaxPeersPerTorrent, .torrentMaxPeersPerTorrent)
        try c.read(&torrentMaxPeersTotal, .torrentMaxPeersTotal)
        try c.read(&torrentDHTEnabled, .torrentDHTEnabled)
        try c.read(&torrentPEXEnabled, .torrentPEXEnabled)
        try c.read(&torrentLSDEnabled, .torrentLSDEnabled)
        try c.read(&torrentUploadLimit, .torrentUploadLimit)
        try c.read(&torrentUploadSlots, .torrentUploadSlots)
        try c.read(&torrentSeedPolicy, .torrentSeedPolicy)
        try c.read(&torrentEncryption, .torrentEncryption)
        try c.read(&torrentUTPEnabled, .torrentUTPEnabled)
        try c.read(&torrentPortForwarding, .torrentPortForwarding)
        try c.read(&schemaVersion, .schemaVersion)
        try c.read(&torrentMaxActiveDownloads, .torrentMaxActiveDownloads)
        try c.read(&torrentMaxActiveSeeds, .torrentMaxActiveSeeds)
        try c.read(&torrentMaxActive, .torrentMaxActive)
        try c.read(&torrentIgnoreSlow, .torrentIgnoreSlow)
        try c.read(&torrentPreallocation, .torrentPreallocation)
        try c.read(&torrentPartSuffix, .torrentPartSuffix)
        try c.read(&torrentWatchFolder, .torrentWatchFolder)
        try c.read(&torrentWatchFolderDeletes, .torrentWatchFolderDeletes)
        try c.read(&torrentBlocklistEnabled, .torrentBlocklistEnabled)
        try c.read(&torrentBlocklistURL, .torrentBlocklistURL)
        try c.read(&torrentUseProxy, .torrentUseProxy)
        try c.read(&searchSources, .searchSources)

        let all = try decoder.container(keyedBy: AnyKey.self)
        for key in all.allKeys where CodingKeys(rawValue: key.stringValue) == nil {
            unknownKeys[key.stringValue] = try all.decode(JSONValue.self, forKey: key)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(downloadDirectory, forKey: .downloadDirectory)
        try c.encode(duplicatePolicy, forKey: .duplicatePolicy)
        try c.encode(sortIntoCategoryFolders, forKey: .sortIntoCategoryFolders)
        try c.encode(compactRows, forKey: .compactRows)
        try c.encode(launchAtLogin, forKey: .launchAtLogin)
        try c.encode(checkForUpdates, forKey: .checkForUpdates)
        try c.encode(showMenuBarItem, forKey: .showMenuBarItem)
        try c.encode(showSpeedInMenuBar, forKey: .showSpeedInMenuBar)
        try c.encode(keepRunningWhenWindowCloses, forKey: .keepRunningWhenWindowCloses)
        try c.encode(removeCompletedAfterDays, forKey: .removeCompletedAfterDays)
        try c.encode(confirmQuitWhileDownloading, forKey: .confirmQuitWhileDownloading)
        try c.encode(welcomeShown, forKey: .welcomeShown)
        try c.encode(defaultConnectionPolicy, forKey: .defaultConnectionPolicy)
        try c.encode(adaptiveStart, forKey: .adaptiveStart)
        try c.encode(adaptiveMaximum, forKey: .adaptiveMaximum)
        try c.encode(maxRunningJobs, forKey: .maxRunningJobs)
        try c.encode(maxTotalConnections, forKey: .maxTotalConnections)
        try c.encode(userAgent, forKey: .userAgent)
        try c.encode(connectTimeout, forKey: .connectTimeout)
        try c.encode(readIdleTimeout, forKey: .readIdleTimeout)
        try c.encode(stallTimeout, forKey: .stallTimeout)
        try c.encode(proxy, forKey: .proxy)
        try c.encode(proxyBypass, forKey: .proxyBypass)
        try c.encode(globalLimit, forKey: .globalLimit)
        try c.encode(defaultJobLimit, forKey: .defaultJobLimit)
        try c.encode(limitEnabled, forKey: .limitEnabled)
        try c.encode(scheduleWindows, forKey: .scheduleWindows)
        try c.encode(bandwidthWindows, forKey: .bandwidthWindows)
        try c.encode(preventSleepWhileDownloading, forKey: .preventSleepWhileDownloading)
        try c.encode(pauseOnConstrainedNetwork, forKey: .pauseOnConstrainedNetwork)
        try c.encode(pauseOnExpensiveNetwork, forKey: .pauseOnExpensiveNetwork)
        try c.encode(clipboardWatch, forKey: .clipboardWatch)
        try c.encode(clipboardAutoAdd, forKey: .clipboardAutoAdd)
        try c.encode(captureExtensions, forKey: .captureExtensions)
        try c.encode(captureMinimumSize, forKey: .captureMinimumSize)
        try c.encode(captureAPIEnabled, forKey: .captureAPIEnabled)
        try c.encode(captureAPIPort, forKey: .captureAPIPort)
        try c.encode(captureAllowedSites, forKey: .captureAllowedSites)
        try c.encode(captureBlockedSites, forKey: .captureBlockedSites)
        try c.encode(notifyOnComplete, forKey: .notifyOnComplete)
        try c.encode(notifyOnFailure, forKey: .notifyOnFailure)
        try c.encode(notifyWhenAllDone, forKey: .notifyWhenAllDone)
        try c.encode(playSound, forKey: .playSound)
        try c.encode(verifyChecksums, forKey: .verifyChecksums)
        try c.encode(autoExtract, forKey: .autoExtract)
        try c.encode(afterExtract, forKey: .afterExtract)
        try c.encode(afterEachDownload, forKey: .afterEachDownload)
        try c.encode(afterAllDownloads, forKey: .afterAllDownloads)
        try c.encode(postCommand, forKey: .postCommand)
        try c.encode(webhook, forKey: .webhook)
        try c.encode(ffmpegPath, forKey: .ffmpegPath)
        try c.encode(preferredVideoHeight, forKey: .preferredVideoHeight)
        try c.encode(mediaContainer, forKey: .mediaContainer)
        try c.encode(feeds, forKey: .feeds)
        try c.encode(torrentPort, forKey: .torrentPort)
        try c.encode(torrentListenEnabled, forKey: .torrentListenEnabled)
        try c.encode(torrentMaxPeersPerTorrent, forKey: .torrentMaxPeersPerTorrent)
        try c.encode(torrentMaxPeersTotal, forKey: .torrentMaxPeersTotal)
        try c.encode(torrentDHTEnabled, forKey: .torrentDHTEnabled)
        try c.encode(torrentPEXEnabled, forKey: .torrentPEXEnabled)
        try c.encode(torrentLSDEnabled, forKey: .torrentLSDEnabled)
        try c.encode(torrentUploadLimit, forKey: .torrentUploadLimit)
        try c.encode(torrentUploadSlots, forKey: .torrentUploadSlots)
        try c.encode(torrentSeedPolicy, forKey: .torrentSeedPolicy)
        try c.encode(torrentEncryption, forKey: .torrentEncryption)
        try c.encode(torrentUTPEnabled, forKey: .torrentUTPEnabled)
        try c.encode(torrentPortForwarding, forKey: .torrentPortForwarding)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(torrentMaxActiveDownloads, forKey: .torrentMaxActiveDownloads)
        try c.encode(torrentMaxActiveSeeds, forKey: .torrentMaxActiveSeeds)
        try c.encode(torrentMaxActive, forKey: .torrentMaxActive)
        try c.encode(torrentIgnoreSlow, forKey: .torrentIgnoreSlow)
        try c.encode(torrentPreallocation, forKey: .torrentPreallocation)
        try c.encode(torrentPartSuffix, forKey: .torrentPartSuffix)
        try c.encode(torrentWatchFolder, forKey: .torrentWatchFolder)
        try c.encode(torrentWatchFolderDeletes, forKey: .torrentWatchFolderDeletes)
        try c.encode(torrentBlocklistEnabled, forKey: .torrentBlocklistEnabled)
        try c.encode(torrentBlocklistURL, forKey: .torrentBlocklistURL)
        try c.encode(torrentUseProxy, forKey: .torrentUseProxy)
        try c.encode(searchSources, forKey: .searchSources)

        var all = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in unknownKeys {
            try all.encode(value, forKey: AnyKey(stringValue: key))
        }
    }
}

extension String {
    fileprivate var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
