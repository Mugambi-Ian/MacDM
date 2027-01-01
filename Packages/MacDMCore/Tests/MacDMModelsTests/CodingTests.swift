import Foundation
import Testing
@testable import MacDMModels

private let date = Date(timeIntervalSince1970: 1_780_000_000.123).roundedToMilliseconds
private let web = URL(string: "https://example.com/a%20b.zip?x=1&y=2")!

private func roundTrip<T: Codable & Equatable>(_ value: T, _ location: SourceLocation = #_sourceLocation) throws {
    for pretty in [false, true] {
        let data = try MacDMJSON.encoder(pretty: pretty).encode(value)
        #expect(try MacDMJSON.decoder().decode(T.self, from: data) == value, sourceLocation: location)
        // Writing what was read gives the same bytes.
        let again = try MacDMJSON.encoder(pretty: pretty).encode(MacDMJSON.decoder().decode(T.self, from: data))
        #expect(again == data, sourceLocation: location)
    }
}

private func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
    try MacDMJSON.decoder().decode(T.self, from: Data(json.utf8))
}

private func object(_ value: some Encodable) throws -> [String: JSONValue] {
    try #require(decode(String(decoding: MacDMJSON.encoder().encode(value), as: UTF8.self), as: JSONValue.self).objectValue)
}

/// Every optional field set, nothing left at its default.
private var fullJob: Job {
    Job(id: UUID(), kind: .hls, name: "movie.mp4", explicitName: true,
        sources: [Source(url: web, state: .ok), Source(url: web, role: .mirror, state: .dead(reason: "404"))],
        destinationDirectory: "/tmp/x", finalPath: "/tmp/x/movie.mp4", totalBytes: Int64.max, receivedBytes: 5,
        status: .failed, category: .images, autoCategory: false, priority: -3, queueIndex: 9,
        connectionPolicy: .fixed(4), speedLimit: 1000,
        request: RequestContext(referer: web, userAgent: "UA", headers: [HTTPHeader(name: "X", value: "1")],
                                hasCookie: true, hasAuthorization: true),
        expectedSHA256: String(repeating: "a", count: 64), verification: .failed(actual: "bb"),
        origin: .feed(id: UUID(), itemGUID: "g"), archiveSetID: "0123",
        postActions: PostActionOverride(autoExtract: true, afterEach: .reveal, runCommand: false, sendWebhook: true),
        media: MediaSelection(videoID: "v", audioIDs: ["a"], subtitleIDs: ["s"], container: .mkv),
        torrent: TorrentState(infoHash: String(repeating: "ab", count: 20), magnet: "magnet:?xt=urn:btih:x",
                              metadataComplete: false, pieceLength: 16384, pieceCount: 3, isPrivate: true,
                              files: [TorrentFile(path: ["a", "b"], length: 4, wanted: false, priority: 1)],
                              trackers: [["udp://t.example:1"]], webSeeds: ["https://w.example/"], uploadedBytes: 1,
                              downloadedBytes: 2, seeding: .active(since: date), seedPolicy: .untilRatio(1.5),
                              infoHashV2: String(repeating: "cd", count: 32), metaVersion: .hybrid,
                              hasEditedTrackers: true, comment: "c", creator: "p", creationDate: date),
        createdAt: date, startedAt: date, completedAt: date,
        lastError: JobError(code: "stalled", message: "m", detail: "d", date: date), warnings: ["w"], extraction: ExtractionResult(folder: "/f", problem: "p"))
}

private var fullSettings: Settings {
    var s = Settings()
    s.downloadDirectory = "/tmp/dl"
    s.duplicatePolicy = .ask
    s.sortIntoCategoryFolders.toggle()
    s.compactRows.toggle()
    s.launchAtLogin.toggle()
    s.showMenuBarItem.toggle()
    s.showSpeedInMenuBar.toggle()
    s.keepRunningWhenWindowCloses.toggle()
    s.removeCompletedAfterDays = 30
    s.confirmQuitWhileDownloading.toggle()
    s.welcomeShown.toggle()
    s.defaultConnectionPolicy = .fixed(3)
    s.adaptiveStart = 4
    s.adaptiveMaximum = 128
    s.maxRunningJobs = 0
    s.maxTotalConnections = 64
    s.userAgent = "UA"
    s.connectTimeout = 16
    s.readIdleTimeout = 31
    s.stallTimeout = 121
    s.proxy = "http://127.0.0.1:8080"
    s.proxyBypass = ["*.local"]
    s.globalLimit = 1
    s.defaultJobLimit = 2
    s.limitEnabled.toggle()
    s.scheduleWindows = [ScheduleWindow(enabled: false, days: [.sunday, .monday, .friday], start: TimeOfDay(hour: 23, minute: 0)!, end: TimeOfDay(hour: 7, minute: 30)!)]
    s.bandwidthWindows = [BandwidthWindow(enabled: false, days: [.tuesday, .saturday], start: TimeOfDay(hour: 9, minute: 5)!, end: TimeOfDay(hour: 17, minute: 0)!, limit: 1_000_000)]
    s.preventSleepWhileDownloading.toggle()
    s.pauseOnConstrainedNetwork.toggle()
    s.pauseOnExpensiveNetwork.toggle()
    s.checkForUpdates.toggle()
    s.clipboardWatch.toggle()
    s.clipboardAutoAdd.toggle()
    s.captureExtensions = ["zip"]
    s.captureMinimumSize = 0
    s.captureAPIEnabled.toggle()
    s.captureAPIPort = 5000
    s.captureAllowedSites = ["a.example"]
    s.captureBlockedSites = ["b.example"]
    s.notifyOnComplete.toggle()
    s.notifyOnFailure.toggle()
    s.notifyWhenAllDone.toggle()
    s.playSound.toggle()
    s.verifyChecksums.toggle()
    s.autoExtract.toggle()
    s.afterExtract = .trash
    s.afterEachDownload = .open
    s.afterAllDownloads = .shutDown
    s.postCommand = PostCommand(text: "echo", enabled: true, runOnFailure: true)
    s.webhook = Webhook(enabled: true, hasURL: true)
    s.ffmpegPath = "/x"
    s.preferredVideoHeight = 720
    s.mediaContainer = .mkv
    s.feeds = [Feed(url: web, title: "F", enabled: false, intervalMinutes: 60, autoDownload: true, include: ["a"], exclude: ["/b/"],
                    minimumSize: 1, maximumSize: 2, destinationDirectory: "/tmp", subfolderPerFeed: false, category: .music,
                    startPaused: true, keepLatest: 3, etag: "\"e\"", lastModified: "m", lastChecked: date, lastError: "x")]
    s.torrentPort = 6000
    s.torrentListenEnabled.toggle()
    s.torrentMaxPeersPerTorrent = 10
    s.torrentMaxPeersTotal = 20
    s.torrentDHTEnabled.toggle()
    s.torrentPEXEnabled.toggle()
    s.torrentLSDEnabled.toggle()
    s.torrentUploadLimit = 3
    s.torrentUploadSlots = 5
    s.torrentSeedPolicy = .untilMinutes(9)
    s.torrentEncryption = .require
    s.torrentUTPEnabled.toggle()
    s.torrentPortForwarding.toggle()
    s.torrentMaxActiveDownloads = 3
    s.torrentMaxActiveSeeds = 3
    s.torrentMaxActive = 3
    s.torrentIgnoreSlow.toggle()
    s.torrentPreallocation = .full
    s.torrentPartSuffix.toggle()
    s.torrentWatchFolder = "/x"
    s.torrentWatchFolderDeletes.toggle()
    s.torrentBlocklistEnabled.toggle()
    s.torrentBlocklistURL = "/x"
    s.torrentUseProxy.toggle()
    s.schemaVersion = 2
    s.searchSources = [SearchSource(id: UUID(), displayName: "Made up", baseURL: URL(string: "https://source.invalid/api")!, enabled: false)]
    return s
}

@Test func S1_everyModelRoundTrips() throws {
    try roundTrip(fullJob)
    try roundTrip(Job(name: "a", sources: [], destinationDirectory: "/tmp"))
    try roundTrip(JobsDocument(jobs: [fullJob, fullJob]))
    try roundTrip(Settings())
    try roundTrip(fullSettings)

    let origins: [JobOrigin] = [.manual, .clipboard, .dragDrop, .urlScheme, .service, .shortcut, .browser(name: "Chrome"),
                                .hyperDM(adopted: true), .browserHistory(name: "Google Chrome", adopted: true), .otherApp(name: "Transmission"),
                                .otherApp(name: "Deluge", ownsFiles: true), .feed(id: UUID(), itemGUID: "x")]
    try roundTrip(origins)
    let states: [SourceState] = [.unknown, .ok, .quarantined, .dead(reason: "gone")]
    try roundTrip(states)
    let verifications: [VerificationState] = [.none, .pending, .passed, .failed(actual: "00")]
    try roundTrip(verifications)
    let policies: [ConnectionPolicy] = [.adaptive(max: 7), .fixed(32)]
    try roundTrip(policies)
    let itemStates: [ItemState] = [.new, .seen, .queued(jobID: UUID()), .skipped(reason: "torrent not supported")]
    try roundTrip(itemStates)
    try roundTrip([SeedPolicy.stopWhenComplete, .untilRatio(0.5), .untilMinutes(3), .forever])
    try roundTrip([SeedingState.notStarted, .active(since: date), .stopped(.policyMet), .stopped(.byOwner), .stopped(.filesMissing)])
    try roundTrip(JobStatus.allCases)
    try roundTrip(JobKind.allCases)
    try roundTrip(MacDMModels.Category.allCases)
    try roundTrip(Weekday.allCases)

    try roundTrip(ResumeState(jobID: UUID(), partPath: "/tmp/a.macdmpart", total: 10, etag: "\"x\"", lastModified: "m",
                              segments: [Segment(start: 0, end: 4, cursor: 2, sourceIndex: 1), Segment(start: 4, end: 10)],
                              sources: [SourceResume(originalURL: web, finalURL: web, etag: "e", lastModified: "l", isDead: true)],
                              adoptedFrom: .hyperDM(metaPath: "/tmp/m", adoptedBytes: 2, date: date), updatedAt: date))
    try roundTrip(HostProfile(host: "h", bestConnections: 12, sawRefusals: true, lastUsed: date))
    try roundTrip(MediaResumeState(jobID: UUID(), selection: MediaSelection(videoID: "1"), tracks: [
        MediaTrackState(id: "1", kind: .video, mediaSequence: 7, pieces: [MediaPieceState(file: "00000.ts", isDone: true, size: 9), MediaPieceState(file: "00001.ts")]),
    ], updatedAt: date))
    try roundTrip(FeedItem(id: "g", feedID: UUID(), title: "t", link: web, published: date,
                           enclosures: [Enclosure(url: web, length: 5, type: "audio/mpeg"), Enclosure(url: web)], state: .seen))
    try roundTrip(CaptureJob(id: UUID(), name: "n", fraction: 0.5, bytesPerSecond: 10, status: .running))
}

@Test func S1_settingsFixtureChangesEveryKey() throws {
    // Guards the hand-written coder: a key that is not encoded, or not covered above, fails here.
    let defaults = try object(Settings())
    let changed = try object(fullSettings)
    #expect(Set(defaults.keys) == Set(Settings.CodingKeys.allCases.map(\.rawValue)))
    for key in Settings.CodingKeys.allCases.map(\.rawValue) {
        #expect(defaults[key] != changed[key], "\(key)")
    }
}

@Test func S1_jsonConventions() throws {
    #expect(try object(ConnectionPolicy.adaptive(max: 32)) == ["type": "adaptive", "max": 32].mapValues { $0 as JSONValue })
    let json = String(decoding: try MacDMJSON.encoder().encode(fullJob), as: UTF8.self)
    #expect(json.contains("https://example.com/a%20b.zip?x=1&y=2"))
    #expect(!json.contains("\n"))
    #expect(json.contains(#""createdAt":"2026-05-28T"#))
    // Sorted, so that the same settings always produce the same file.
    let window = String(decoding: try MacDMJSON.encoder().encode(fullSettings.scheduleWindows[0]), as: UTF8.self)
    #expect(window.contains(#"["monday","friday","sunday"]"#))
}

@Test func datesKeepMilliseconds() throws {
    for milliseconds in 0..<1000 {
        let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(milliseconds) / 1000)
        let text = MacDMJSON.string(from: date)
        #expect(text.hasSuffix(String(format: ".%03dZ", milliseconds)))
        #expect(MacDMJSON.date(from: text) == date.roundedToMilliseconds)
    }
    #expect(MacDMJSON.date(from: "2026-12-27T10:00:00Z") == MacDMJSON.date(from: "2026-12-27T10:00:00.000Z"))
    #expect(MacDMJSON.date(from: "yesterday") == nil)
}

@Test func S2_unknownAndMissingKeys() throws {
    let id = UUID()
    let document: JobsDocument = try decode("""
        {"schemaVersion": 1, "future": {"a": [1]}, "jobs": [{
          "id": "\(id.uuidString)", "name": "x.part02.rar", "destinationDirectory": "/tmp", "novel": null,
          "sources": [{"url": "https://example.com/x.part02.rar", "extra": true}]
        }]}
        """)
    let job = try #require(document.jobs.first)
    #expect(job.id == id)
    #expect(job.kind == .http)
    #expect(job.status == .paused)
    #expect(job.category == .archives)
    #expect(job.autoCategory)
    #expect(job.connectionPolicy == .adaptive(max: 32))
    #expect(job.origin == .manual)
    #expect(job.verification == .none)
    #expect(job.request == RequestContext())
    #expect(job.sources == [Source(url: URL(string: "https://example.com/x.part02.rar")!)])
    #expect(job.warnings.isEmpty)
    #expect(job.torrent == nil)

    #expect(try decode("{}") == Settings())
    let feed: Feed = try decode(#"{"id": "\#(id.uuidString)", "url": "https://example.com/feed"}"#)
    #expect(feed == Feed(id: id, url: URL(string: "https://example.com/feed")!))
}

@Test func S2_typeErrorsAreStrict() {
    #expect(throws: DecodingError.self) { try decode(#"{"maxRunningJobs": "three"}"#, as: Settings.self) }
    #expect(throws: DecodingError.self) { try decode(#"{"schemaVersion": 1}"#, as: JobsDocument.self) }
    #expect(throws: DecodingError.self) { try decode(#"{"type": "warp"}"#, as: ConnectionPolicy.self) }
    #expect(throws: DecodingError.self) { try decode(#"{"hour": 24, "minute": 0}"#, as: TimeOfDay.self) }
}

@Test func S2_settingsKeepUnknownKeys() throws {
    var settings: Settings = try decode(#"{"compactRows": true, "cloud": {"list": [1, 2.5, null, "x", true]}, "level": 9007199254740993}"#)
    settings.compactRows = false
    let written = try object(settings)
    #expect(written["cloud"] == ["list": [1, 2.5, nil, "x", true]] as JSONValue)
    #expect(written["level"] == 9_007_199_254_740_993)
    #expect(written["compactRows"] == false)
    try roundTrip(settings)
}

@Test func settingsDefaultsMatchTheSpec() {
    let s = Settings()
    #expect(s.downloadDirectory.hasSuffix("/Downloads"))
    #expect(s.duplicatePolicy == .number && s.showMenuBarItem && s.keepRunningWhenWindowCloses)
    #expect(s.defaultConnectionPolicy == .adaptive(max: 32) && s.adaptiveStart == 8 && s.maxRunningJobs == 3)
    #expect(s.adaptiveMaximum == 32)
    #expect(s.userAgent == "MacDM/1.0 (Macintosh)")
    #expect((s.connectTimeout, s.readIdleTimeout, s.stallTimeout) == (15, 30, 120))
    #expect(s.captureMinimumSize == 5_242_880 && s.captureAPIPort == 47611 && s.captureAPIEnabled)
    #expect(Set(s.captureExtensions).isSuperset(of: ["mp4", "mp3", "zip", "dmg", "pdf", "iso"]))
    #expect(Set(s.captureExtensions).count == s.captureExtensions.count)
    #expect(!s.captureExtensions.contains("png") && !s.captureExtensions.contains("docx"))
    #expect(s.preventSleepWhileDownloading && !s.pauseOnConstrainedNetwork && !s.pauseOnExpensiveNetwork)
    #expect(s.torrentPort == 51413 && s.torrentListenEnabled && s.torrentMaxPeersPerTorrent == 50 && s.torrentMaxPeersTotal == 200)
    #expect(s.torrentDHTEnabled && s.torrentPEXEnabled && s.torrentLSDEnabled && s.torrentUploadLimit == 0 && s.torrentUploadSlots == 4)
    #expect(s.torrentSeedPolicy == .untilRatio(1.0))
    #expect(s.torrentMaxActiveDownloads == 5 && s.torrentMaxActiveSeeds == 10 && s.torrentMaxActive == 15 && s.torrentIgnoreSlow)
    #expect(s.torrentPreallocation == .sparse && !s.torrentPartSuffix && s.torrentWatchFolder.isEmpty && !s.torrentWatchFolderDeletes)
    // There is no list and no address of one.
    #expect(!s.torrentBlocklistEnabled && s.torrentBlocklistURL.isEmpty && !s.torrentUseProxy)
    #expect(s.torrentEncryption == .prefer && s.torrentPortForwarding && s.torrentUTPEnabled)
    #expect(s.verifyChecksums && !s.autoExtract && !s.postCommand.enabled && !s.webhook.enabled)
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }
}

@Test func aTorrentIsKnownByEachOfItsHashes() {
    let v1 = String(repeating: "ab", count: 20)
    let v2 = String(repeating: "0c", count: 32)
    let short = String(v2.prefix(40))
    let old = TorrentState(infoHash: v1)
    let pure = TorrentState(infoHash: short, infoHashV2: v2, metaVersion: .v2)
    let hybrid = TorrentState(infoHash: v1, infoHashV2: v2, metaVersion: .hybrid, infoHashV1: v1)
    // Added by its version 2 hash; the metadata showed the other one later.
    let learned = TorrentState(infoHash: short, infoHashV2: v2, metaVersion: .hybrid, infoHashV1: v1)
    #expect(old.plainMagnet == "magnet:?xt=urn:btih:\(v1)")
    #expect(pure.plainMagnet == "magnet:?xt=urn:btmh:1220\(v2)")
    #expect(hybrid.plainMagnet == "magnet:?xt=urn:btih:\(v1)&xt=urn:btmh:1220\(v2)" && learned.plainMagnet == hybrid.plainMagnet)
    #expect(TorrentLink.plainMagnet(hybrid)?.absoluteString == hybrid.plainMagnet)
    for hash in [v1, v2, short, v1.uppercased()] { #expect(hybrid.isKnown(as: hash) && learned.isKnown(as: hash)) }
    #expect(old.isSameTorrent(as: learned) && pure.isSameTorrent(as: hybrid) && !old.isSameTorrent(as: pure))
}
