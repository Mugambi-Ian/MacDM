import Foundation
import MacDMEngine
@testable import MacDMImport
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

private let mebibyte: Int64 = 1 << 20

/// An importer over a fixture's folders.
private struct Harness {
    let fixture: BrowserFixture
    let inserter: RecordingInserter
    let resume = MemoryResumeStore()
    let importer: BrowserImporter

    init(_ fixture: BrowserFixture, existing: [Job] = [], running: Set<ChromiumBrowser> = [], limit: Int = BrowserImporter.importLimit,
         hooks change: (inout ImportHooks) -> Void = { _ in }) {
        self.fixture = fixture
        let inserter = RecordingInserter(existing)
        self.inserter = inserter
        var hooks = ImportHooks()
        change(&hooks)
        let downloads = fixture.downloads
        importer = BrowserImporter(environment: BrowserImportEnvironment(
            supportDirectory: fixture.support, dataDirectory: fixture.paths.dataDirectory, temporaryDirectory: fixture.scratch,
            existingJobs: { await inserter.jobs }, inserter: inserter, resumeStore: resume,
            downloadDirectory: { downloads }, isRunning: { running.contains($0) }), hooks: hooks, importLimit: limit)
    }

    /// Everything of every profile.
    func importAll(_ kinds: Set<BrowserDownloadKind> = Set(BrowserDownloadKind.allCases), continues: Bool = true) async throws -> BrowserImportSummary {
        let profiles = Set(importer.browsers().flatMap(\.profiles).map(\.id))
        return try await importer.importDownloads(BrowserImportSelection(profiles: profiles, kinds: kinds, continuesPartialFiles: continues))
    }

    func only() async throws -> BrowserScan.Profile { try #require(try await importer.scan().profiles.first) }
    var scratchIsEmpty: Bool { (try? FileManager.default.contentsOfDirectory(atPath: BrowserFixture.path(fixture.scratch)).isEmpty) == true }
}

extension RecordingInserter {
    fileprivate func job(_ name: String) -> Job? { jobs.first { $0.name == name } }
}

@Suite struct BrowserImportTests {
    let fixture: BrowserFixture
    init() throws { fixture = try BrowserFixture() }

    private func link(_ name: String) -> [String] { ["https://files.example.com/\(name)"] }

    // MARK: Browsers and profiles

    @Test func findsBrowsersAndTheirProfilesByName() async throws {
        for browser in ChromiumBrowser.allCases { try fixture.addBrowser(browser, profiles: ["Default": "Me at \(browser.name)"]) }
        try fixture.addBrowser(.chrome, profiles: ["Default": "Home", "Profile 2": "Work\u{202E}\n", "Profile 10": "", "../Brave": "Outside"])
        // Not in `Local State`; and a folder that is no profile.
        for name in ["Profile 3", "Crashpad"] {
            try FileManager.default.createDirectory(at: fixture.profile(.chrome, name), withIntermediateDirectories: true)
        }
        let found = Harness(fixture).importer.browsers()
        #expect(found.map(\.browser) == ChromiumBrowser.allCases)
        #expect(found[0].profiles.map(\.directoryName) == ["Default", "Profile 2", "Profile 3", "Profile 10"])
        #expect(found[0].profiles.map(\.name) == ["Home", "Work", "Profile 3", "Profile 10"])
        #expect(found[2].profiles.map(\.name) == ["Me at Brave"])
        #expect(Set(found.flatMap(\.profiles).map(\.id)).count == 9)
    }

    @Test func aDamagedLocalStateFallsBackToTheFolders() throws {
        try FileManager.default.createDirectory(at: fixture.profile(.edge, "Profile 1"), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: fixture.root(.edge).appending(path: "Local State"))
        #expect(BrowserFinder(supportDirectory: fixture.support).browsers().flatMap(\.profiles).map(\.name) == ["Profile 1"])
    }

    @Test func nothingThereIsNothingFound() async throws {
        let harness = Harness(fixture)
        #expect(try await harness.importer.scan() == BrowserScan(profiles: []))
        try fixture.addBrowser(.vivaldi, profiles: [:])
        #expect(try await harness.importer.scan() == BrowserScan(profiles: [], withoutProfiles: [.vivaldi]))
        #expect(try await harness.importAll() == BrowserImportSummary())
    }

    // MARK: States

    @Test func eachStateBecomesTheRightKind() async throws {
        try fixture.writeFile("done.zip")
        try fixture.addChrome([
            .init(links: ["https://example.com/get", "https://files.example.com/done.zip"], target: "done.zip", referrer: "https://example.com/page?q=1#top"),
            .init(links: link("gone.zip"), target: "gone.zip"),
            .init(state: .interrupted, links: link("half.zip"), target: "half.zip", received: 400, ended: nil),
            .init(state: .cancelled, links: link("stopped.zip"), target: "stopped.zip", received: 0, total: 0),
            .init(state: .bug, links: link("old.zip"), target: "old.zip", received: 0),
            .init(state: .inProgress, links: link("open.zip"), target: "open.zip", received: 10),
        ])
        let before = try fixture.fingerprints()
        let harness = Harness(fixture)
        let scan = try await harness.only()
        #expect(scan.profile.name == "Personal")
        #expect(scan.counts == [.finished: 1, .missingFile: 1, .unfinished: 2, .cancelled: 2])
        #expect(scan.leftOut.isEmpty && scan.problem == nil && scan.continuable == 0)
        #expect(await harness.inserter.jobs.isEmpty, "a scan adds nothing")

        // Without the ones whose file is gone.
        let first = try await harness.importAll([.finished, .unfinished, .cancelled])
        #expect(first.imported == [.finished: 1, .unfinished: 2, .cancelled: 2])
        let done = try #require(await harness.inserter.job("done.zip"))
        #expect(done.status == .completed && done.finalPath == fixture.downloads + "/done.zip" && done.totalBytes == 1_000 && done.receivedBytes == 1_000)
        #expect(done.primaryURL?.absoluteString == "https://files.example.com/done.zip")
        #expect(done.request.referer?.absoluteString == "https://example.com/", "another site gets the site only")
        #expect(done.origin == .browserHistory(name: "Google Chrome", adopted: false))
        #expect(done.createdAt == Date(timeIntervalSince1970: 1_760_000_000) && done.completedAt == Date(timeIntervalSince1970: 1_760_000_060))
        for name in ["half.zip", "stopped.zip", "old.zip", "open.zip"] {
            let job = try #require(await harness.inserter.job(name))
            #expect(job.status == .paused && job.receivedBytes == 0 && job.finalPath == nil && job.destinationDirectory == fixture.downloads)
        }
        #expect(await harness.inserter.job("stopped.zip")?.totalBytes == nil)
        #expect(await harness.inserter.job("gone.zip") == nil)

        #expect(try await harness.importAll([.missingFile]).imported == [.missingFile: 1])
        let gone = try #require(await harness.inserter.job("gone.zip"))
        #expect(gone.status == .completed && gone.finalPath == fixture.downloads + "/gone.zip")
        #expect(try fixture.fingerprints() == before)
        #expect(harness.scratchIsEmpty)
    }

    @Test func whileTheBrowserIsOpenItsRunningDownloadsAreLeft() async throws {
        try fixture.addChrome([.init(state: .inProgress, links: link("a")), .init(state: .interrupted, links: link("b"), target: "b")])
        let scan = try await Harness(fixture, running: [.chrome]).only()
        #expect(scan.counts == [.unfinished: 1] && scan.leftOut == [.stillDownloading: 1])
    }

    @Test(arguments: [(Int64(0), true), (6, true), (9, true), (15, true), (16, true), (1, false), (2, false), (3, false), (4, false), (5, false),
                      (7, false), (8, false), (11, false), (14, false), (17, false), (99, false), (-1, false)])
    func dangerousDownloadsStayOut(danger: Int64, isImported: Bool) async throws {
        try fixture.addChrome([.init(state: .interrupted, danger: danger)])
        let scan = try await Harness(fixture).only()
        #expect(scan.counts == (isImported ? [.unfinished: 1] : [:]))
        #expect(scan.leftOut == (isImported ? [:] : [.dangerous: 1]))
    }

    @Test(arguments: ["blob:https://example.com/1", "data:text/plain,hello", "file:///etc/hosts", "chrome-extension://abc/x", "filesystem:https://a/b",
                      "javascript:alert(1)", "ftp://files.example.com/a", "https://", "not a link"])
    func otherLinksStayOut(_ address: String) async throws {
        try fixture.writeFile("a.zip")
        try fixture.addChrome([.init(links: ["https://example.com/", address]), .init(links: [])])
        let scan = try await Harness(fixture).only()
        #expect(scan.counts.isEmpty && scan.leftOut == [.unsupportedLink: 1, .unusable: 1])
    }

    @Test func credentialsInALinkAreDropped() async throws {
        try fixture.addChrome([.init(state: .cancelled, links: ["https://me:secret@files.example.com/a.zip"], tabURL: "https://me:secret@files.example.com/p?x=1")])
        let harness = Harness(fixture)
        _ = try await harness.importAll()
        let job = try #require(await harness.inserter.jobs.first)
        #expect(job.primaryURL?.absoluteString == "https://files.example.com/a.zip" && !job.request.hasAuthorization)
        #expect(job.request.referer?.absoluteString == "https://files.example.com/p?x=1")
    }

    @Test func aSecurePageIsNotNamedToAnInsecureAddress() {
        let row = HistoryRow(link: "http://a.example/x", firstLink: "https://b.example/y", referrer: "https://a.example/page", received: 0)
        #expect(HistorySorter.referrer(of: row, for: URL(string: "http://a.example/x")!) == nil)
        #expect(HistorySorter.referrer(of: HistoryRow(link: "https://a.example/x", firstLink: "https://b.example/y?z", received: 0),
                                       for: URL(string: "https://a.example/x")!)?.absoluteString == "https://b.example/")
    }

    /// Asking for its address again would get another answer, saved under the file's name.
    @Test func whatAFormFetchedIsNotFetchedAgain() async throws {
        try fixture.writeFile("done.pdf")
        try fixture.addChrome([
            .init(links: link("export"), target: "done.pdf", method: "POST"),
            .init(state: .interrupted, links: link("export"), target: "half.pdf", total: 2_000, method: "POST"),
            .init(state: .cancelled, links: link("export"), target: "stopped.pdf", total: 3_000, method: "post"),
            .init(state: .cancelled, links: link("plain"), target: "plain.pdf", method: ""),
        ])
        let harness = Harness(fixture)
        let summary = try await harness.importAll()
        #expect(summary.imported == [.finished: 1, .cancelled: 1])
        #expect(Set(await harness.inserter.jobs.map(\.name)) == ["done.pdf", "plain.pdf"])
    }

    /// "Move to Trash" acts on the path of a finished download.
    @Test func finishedEntriesNeverPointIntoABrowserOrMacDM() async throws {
        try fixture.addBrowser(.chrome, profiles: ["Default": "A"])
        let own = BrowserFixture.path(fixture.paths.dataDirectory) + "/jobs.json"
        try Data("{}".utf8).write(to: URL(filePath: own))
        let alias = fixture.downloads + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: BrowserFixture.path(fixture.root(.chrome)))
        try fixture.write([
            .init(links: link("1"), target: BrowserFixture.path(fixture.history(.chrome))), .init(links: link("2"), target: own),
            .init(links: link("3"), target: alias + "/Local State"),
            .init(links: link("4"), target: BrowserFixture.path(fixture.root(.brave)) + "/gone.crx"),
        ], to: fixture.history(.chrome))
        let harness = Harness(fixture)
        let summary = try await harness.importAll()
        #expect(summary.imported.isEmpty && summary.leftOut == [.unusable: 4])
        #expect(await harness.inserter.jobs.isEmpty)
    }

    @Test func aFolderInPlaceOfTheFileIsNotTheDownload() async throws {
        try FileManager.default.createDirectory(atPath: fixture.downloads + "/photos", withIntermediateDirectories: true)
        try fixture.addChrome([.init(links: link("photos"), target: "photos")])
        let harness = Harness(fixture)
        #expect(try await harness.importAll().leftOut == [.unusable: 1])
        #expect(await harness.inserter.jobs.isEmpty)
    }

    // MARK: Repeats

    @Test func aSecondImportAddsNothing() async throws {
        try fixture.writeFile("one.zip")
        try fixture.writeFile("one (1).zip")
        try fixture.addChrome([
            .init(links: link("one.zip"), target: "one.zip"), .init(links: link("one.zip"), target: "one (1).zip"),
            .init(links: link("gone.zip"), target: "gone.zip"), .init(state: .interrupted, links: link("half.zip"), target: "half.zip"),
            .init(state: .cancelled, links: link("nosize"), target: "x", total: 0),
        ])
        let harness = Harness(fixture)
        #expect(try await harness.importAll().total == 5)
        #expect(await harness.inserter.jobs.count == 5)
        let again = try await harness.importAll()
        #expect(again.total == 0 && again.leftOut == [.alreadyInMacDM: 5])
        #expect(await harness.inserter.jobs.count == 5)
        #expect(try await harness.only().counts.isEmpty)
    }

    @Test func whatMacDMHasIsLeftOut() async throws {
        try fixture.writeFile("moved.zip")
        try fixture.writeFile("same place.zip")
        let here = [
            Job(name: "renamed", sources: [Source(url: URL(string: "https://files.example.com/moved.zip")!)], destinationDirectory: "/elsewhere",
                finalPath: "/elsewhere/renamed", totalBytes: 1_000, status: .completed, queueIndex: 7),
            Job(name: "same place.zip", sources: [Source(url: URL(string: "https://other.example.com/")!)], destinationDirectory: fixture.downloads,
                finalPath: fixture.downloads + "/same place.zip", totalBytes: 5, status: .completed),
        ]
        try fixture.addChrome([
            .init(links: link("moved.zip"), target: "moved.zip"), .init(links: link("same"), target: "same place.zip"),
            // The same link with another size is another download.
            .init(state: .interrupted, links: link("moved.zip"), target: "new.zip", total: 2_000),
        ])
        let harness = Harness(fixture, existing: here)
        let summary = try await harness.importAll()
        #expect(summary.imported == [.unfinished: 1] && summary.leftOut == [.alreadyInMacDM: 2])
        #expect(await harness.inserter.jobs.last?.queueIndex == 8)
    }

    @Test func repeatsWithinAListAndBetweenProfilesCountOnce() async throws {
        try fixture.writeFile("a.zip")
        try fixture.addBrowser(.chrome, profiles: ["Default": "A", "Profile 1": "B"])
        let day = Date(timeIntervalSince1970: 1_760_100_000)
        try fixture.write([
            .init(links: link("old"), target: "a.zip"), .init(links: link("new"), target: "a.zip", started: day),
            .init(state: .interrupted, links: link("try"), target: "t"), .init(state: .interrupted, links: link("try"), target: "t (1)", started: day),
            // Tried before it worked.
            .init(state: .interrupted, links: link("new"), target: "u"),
        ], to: fixture.history(.chrome))
        try fixture.write([.init(links: link("elsewhere"), target: "a.zip"), .init(state: .interrupted, links: link("own"), target: "o")],
                          to: fixture.history(.chrome, "Profile 1"))
        let harness = Harness(fixture)
        let scan = try await harness.importer.scan()
        #expect(scan.profiles.map(\.counts) == [[.finished: 1, .unfinished: 1], [.finished: 1, .unfinished: 1]])
        #expect(scan.profiles[0].leftOut == [.repeated: 3])
        let summary = try await harness.importAll()
        #expect(summary.imported == [.finished: 1, .unfinished: 2] && summary.leftOut == [.repeated: 3, .alreadyInMacDM: 1])
        #expect(await harness.inserter.job("a.zip")?.primaryURL?.lastPathComponent == "new", "the newest entry counts")
        #expect(await harness.inserter.job("t (1)") != nil)
    }

    /// Whichever profile is read first, a file that is there is not fetched again.
    @Test(arguments: [("Default", "Profile 1"), ("Profile 1", "Default")])
    func aFileFinishedInOneProfileIsNotFetchedForAnother(finished: String, stopped: String) async throws {
        try fixture.writeFile("a.zip")
        try fixture.addBrowser(.chrome, profiles: ["Default": "A", "Profile 1": "B"])
        try fixture.write([.init(links: link("a.zip"), target: "a.zip")], to: fixture.history(.chrome, finished))
        try fixture.write([.init(state: .cancelled, links: link("a.zip"), target: "a.zip")], to: fixture.history(.chrome, stopped))
        let harness = Harness(fixture)
        let summary = try await harness.importAll()
        #expect(summary.imported == [.finished: 1] && summary.leftOut == [.alreadyInMacDM: 1])
        #expect(await harness.inserter.jobs.map(\.status) == [.completed])
    }

    // MARK: Continuing

    private static let lastModified = "Thu, 01 Jan 2026 00:00:00 GMT"

    /// 12 of 32 MiB, as Chrome leaves them.
    private func partial(_ url: String = "https://files.example.com/big.bin", seed: Int = 5, age: TimeInterval = 600) throws -> BrowserFixture.Row {
        let size = 32 * mebibyte, received = 12 * mebibyte + 777
        try fixture.writeFile("big.bin.crdownload", RangeContent(seed: seed, size: size).data(0..<received), age: age)
        return BrowserFixture.Row(state: .interrupted, links: [url], target: "big.bin", current: "big.bin.crdownload", received: received, total: size,
                                  ended: nil, etag: "\"v1\"")
    }

    @Test func aPartialFileIsCopiedAndContinued() async throws {
        try fixture.addChrome([try partial()])
        let before = try fixture.fingerprints()
        let harness = Harness(fixture)
        #expect(try await harness.only().continuable == 1)
        let summary = try await harness.importAll()
        #expect(summary.continued == 1 && summary.notContinued.isEmpty)
        let job = try #require(await harness.inserter.jobs.first)
        #expect(job.origin == .browserHistory(name: "Google Chrome", adopted: true) && job.status == .paused)
        let state = try #require(try harness.resume.load(job.id))
        try Segment.validate(state.segments, total: state.total)
        #expect(state.total == 32 * mebibyte && state.etag == "\"v1\"" && state.receivedBytes == job.receivedBytes)
        #expect(state.receivedBytes >= 11 * mebibyte && state.receivedBytes <= 11 * mebibyte + 777)
        #expect(state.partPath == fixture.downloads + "/big.bin.macdmpart")
        let copy = try Data(contentsOf: URL(filePath: state.partPath))
        #expect(copy.count == 32 * mebibyte)
        #expect(copy.prefix(Int(state.receivedBytes)) == RangeContent(seed: 5, size: 32 * mebibyte).data(0..<state.receivedBytes))
        #expect(try fixture.fingerprints() == before, "the browser's own partial file stays as it was")
    }

    /// The lock of Finder comes along with a clone, which then cannot be written to or even deleted.
    @Test func aLockedPartialFileIsContinuedToo() async throws {
        try fixture.addChrome([try partial()])
        let file = fixture.downloads + "/big.bin.crdownload"
        #expect(chflags(file, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: fixture.downloads)) ?? [] { chflags(fixture.downloads + "/" + name, 0) }
        }
        let harness = Harness(fixture)
        let summary = try await harness.importAll()
        #expect(summary.continued == 1 && summary.notContinued.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.downloads).sorted() == ["big.bin.crdownload", "big.bin.macdmpart"])
        var info = stat()
        #expect(lstat(fixture.downloads + "/big.bin.macdmpart", &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) == 0)
        #expect(lstat(file, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0)
    }

    @Test func withoutCloningThePartialFileIsCopied() async throws {
        try fixture.addChrome([try partial()])
        let harness = Harness(fixture) { $0.supportsCloning = { _ in false } }
        let fractions = Mutex<[Double]>([])
        let summary = try await harness.importer.importDownloads(BrowserImportSelection(profiles: ["chrome/Default"])) {
            if case .continuing(_, let fraction) = $0 { fractions.withLock { $0.append(fraction) } }
        }
        #expect(summary.continued == 1 && fractions.withLock { $0.last } == 1)
        let full = Harness(fixture) { $0.supportsCloning = { _ in false }; $0.freeBytes = { _ in 100 } }
        #expect(try await full.importAll().notContinued == [AdoptionRefusal.noSpace.reason: 1])
    }

    enum Obstacle: CaseIterable { case longer, noSize, noValidator, weakTag, badTag, changing, small, complete, link, missing }

    @Test(arguments: Obstacle.allCases)
    func otherPartialFilesStartFromTheBeginning(_ obstacle: Obstacle) async throws {
        var row = try partial(age: obstacle == .changing ? 1 : 600)
        var reason: String? = AdoptionRefusal.noBrowserValidator.reason
        switch obstacle {
        case .longer: (row.received, reason) = (row.received - 5, AdoptionRefusal.sizeMismatch.reason)
        case .noSize: (row.total, reason) = (0, AdoptionRefusal.unknownSize.reason)
        case .noValidator: row.etag = ""
        case .weakTag: row.etag = "W/\"v1\""
        case .badTag: (row.etag, row.lastModified) = ("v1\r\nX: y", "yesterday")
        case .changing: reason = AdoptionRefusal.stillChanging.reason
        case .small:
            try fixture.writeFile("big.bin.crdownload", Data(repeating: 1, count: 1_000))
            (row.received, reason) = (1_000, AdoptionRefusal.tooLittle.reason)
        case .complete: (row.total, reason) = (row.received, AdoptionRefusal.sizeMismatch.reason)
        case .link:
            let path = fixture.downloads + "/big.bin.crdownload"
            try FileManager.default.moveItem(atPath: path, toPath: path + ".real")
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".real")
            reason = nil
        case .missing: (row.current, reason) = ("other.crdownload", nil)
        }
        try fixture.addChrome([row])
        let harness = Harness(fixture)
        #expect(try await harness.only().continuable == 0)
        let summary = try await harness.importAll()
        #expect(summary.imported == [.unfinished: 1] && summary.continued == 0)
        #expect(summary.notContinued == (reason.map { [$0: 1] } ?? [:]))
        let job = try #require(await harness.inserter.jobs.first)
        #expect(job.receivedBytes == 0 && job.origin == .browserHistory(name: "Google Chrome", adopted: false))
        #expect(try harness.resume.load(job.id) == nil)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: fixture.downloads)).contains { $0.hasSuffix(".macdmpart") })
    }

    @Test func aLastModifiedDateIsEnough() async throws {
        var row = try partial()
        (row.etag, row.lastModified) = ("", Self.lastModified)
        try fixture.addChrome([row])
        #expect(try await Harness(fixture).importAll().continued == 1)
        let harness = Harness(fixture)
        #expect(try await harness.importAll(continues: false).notContinued == [AdoptionRefusal.notRequested.reason: 1])
    }

    @Test(.needsRealEngine, arguments: ["v1", "v2"])
    func theEngineContinuesOnlyTheSameFile(serverTag: String) async throws {
        let size = 32 * mebibyte
        let server = try await RangeServer.start()
        defer { server.stop() }
        try fixture.addChrome([try partial(server.url("big.bin", size: size, seed: 5, ["etag": serverTag]).absoluteString)])
        let harness = Harness(fixture)
        _ = try await harness.importAll()
        let job = try #require(await harness.inserter.jobs.first)
        let engine = DownloadEngine(environment: EngineEnvironment(
            resumeStore: harness.resume, secrets: MemorySecretStore(), hostProfiles: MemoryHostProfileStore(), settings: { EngineSettings() },
            sessionFactory: SessionFactory { configuration, delegate, queue in
                LoopbackGuard.install(in: configuration)
                return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
            }))
        var last: JobEvent?
        for await event in await engine.start(JobRequest(job: job), resume: try harness.resume.load(job.id)) { last = event }
        if serverTag == "v1" {
            guard case .finished(let finished) = last else { Issue.record("did not finish: \(String(describing: last))"); return }
            #expect(try HyperDMFixture.sha256(finished.partPath) == RangeContent(seed: 5, size: size).sha256)
            let asked = try server.requests().filter { $0.range != "bytes=0-0" }.compactMap(\.first)
            #expect(!asked.isEmpty && asked.allSatisfy { $0 >= job.receivedBytes }, "what was there is not fetched again")
        } else {
            guard case .failed(let error, _) = last else { Issue.record("did not fail: \(String(describing: last))"); return }
            #expect(error == .resourceChanged)
        }
    }

    // MARK: Histories that cannot be read

    @Test func oneBadHistoryDoesNotStopTheOthers() async throws {
        try fixture.addBrowser(.chrome, profiles: ["Default": "Good", "Profile 1": "Damaged", "Profile 2": "New", "Profile 3": "None", "Profile 4": "Folder"])
        try fixture.write([.init(state: .cancelled)], to: fixture.history(.chrome))
        try Data(repeating: 0x41, count: 20_000).write(to: fixture.history(.chrome, "Profile 1"))
        let new = try BrowserFixture.Database(fixture.history(.chrome, "Profile 2"))
        try new.run("CREATE TABLE downloads (id INTEGER PRIMARY KEY, target BLOB); CREATE TABLE downloads_url_chains (id, chain_index, url);")
        try FileManager.default.createDirectory(at: fixture.history(.chrome, "Profile 4"), withIntermediateDirectories: true)
        let harness = Harness(fixture)
        let scan = try await harness.importer.scan()
        #expect(scan.profiles.map(\.problem) == [nil, .damaged, .unknownFormat, .missing, .unreadable])
        #expect(scan.profiles[0].counts == [.cancelled: 1])
        let summary = try await harness.importAll()
        #expect(summary.total == 1 && summary.failures.map(\.problem) == [.damaged, .unknownFormat, .missing, .unreadable])
        #expect(harness.scratchIsEmpty)
        #expect(Set(HistoryProblem.allCases.map(\.message)).count == HistoryProblem.allCases.count)
    }

    @Test func damageInTheMiddleIsReported() async throws {
        try fixture.addChrome((0..<2_000).map { .init(state: .cancelled, links: link("\($0)"), target: "\($0)") })
        let file = try FileHandle(forUpdating: fixture.history(.chrome))
        let size = try file.seekToEnd()
        try file.seek(toOffset: 4_096 * 3)
        try file.write(contentsOf: Data(repeating: 0xFF, count: Int(size) - 4_096 * 3))
        try file.close()
        #expect(try await Harness(fixture).only().problem == .damaged)
    }

    /// What the browser does while it runs: it holds the lock, with or without a change half written.
    @Test func aLockedHistoryIsReadAsItWasLastSaved() async throws {
        try fixture.addChrome([.init(state: .cancelled)])
        let browser = try BrowserFixture.Database(fixture.history(.chrome))
        try browser.run("BEGIN EXCLUSIVE;")
        let harness = Harness(fixture)
        #expect(try await harness.only().counts == [.cancelled: 1])

        try browser.run("PRAGMA cache_size=1; PRAGMA cache_spill=1;")
        // More than fits, so that some of it is in the database already and the journal is needed to undo it.
        let long = String(repeating: "r", count: 200_000)
        try fixture.insert((0..<20).map { .init(state: .cancelled, links: link("new\($0)"), target: "new\($0)", referrer: long) }, into: browser, firstID: 100)
        let before = try fixture.fingerprints()
        #expect(before.keys.contains { $0.hasSuffix("History-journal") })
        let halfway = try await harness.only()
        #expect(halfway.problem == .busy, "\(halfway)")
        #expect(try fixture.fingerprints() == before)
        try browser.run("COMMIT;")
        #expect(try await harness.only().counts == [.cancelled: 21])
    }

    @Test func changesStillInTheLogAreRead() async throws {
        try fixture.addBrowser(.chrome, profiles: ["Default": "A"])
        let browser = try BrowserFixture.Database(fixture.history(.chrome))
        try browser.run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;" + BrowserFixture.tables)
        try fixture.insert([.init(state: .cancelled)], into: browser)
        let before = try fixture.fingerprints()
        #expect(before.keys.contains { $0.hasSuffix("History-wal") })
        #expect(try await Harness(fixture).only().counts == [.cancelled: 1])
        #expect(try fixture.fingerprints() == before)
    }

    // MARK: Hostile content

    @Test func hostileValuesAreHarmless() async throws {
        let far = Date(timeIntervalSince1970: 9_000_000_000_000)
        try fixture.addBrowser(.chrome, profiles: ["Default": "A"])
        try fixture.write([
            .init(links: link("1"), target: "/../../etc/hosts"), .init(links: link("2"), target: "relative/../x"),
            .init(links: link("3"), target: ""), .init(links: link("4"), target: "/"),
            .init(state: .interrupted, links: link("5"), target: "/a/../b/five", received: -5, total: .max, started: far, ended: far),
            .init(state: .interrupted, links: ["https://files.example.com/" + String(repeating: "x", count: 70_000)], target: "long"),
            .init(state: .interrupted, links: link("6"), target: String(repeating: "y", count: 5_000)),
            .init(state: .interrupted, links: link("7"), target: BrowserFixture.path(fixture.profile(.chrome)) + "/seven"),
            .init(state: .interrupted, links: link("8"), target: BrowserFixture.path(fixture.paths.dataDirectory) + "/eight"),
            .init(state: .interrupted, links: link("9"), target: "ni\u{202E}ne.exe"),
        ], to: fixture.history(.chrome))
        let database = try BrowserFixture.Database(fixture.history(.chrome))
        // Values of the wrong type.
        try database.run("INSERT INTO downloads SELECT 50,x'00',x'FF00',x'FF','soon',x'01','big','four','none',0,x'','never',0,0,0,x'FE',x'',x'','','','','','','',x'','','',''")
        try database.run("INSERT INTO downloads SELECT 51,'','','',1,'x','y',4,0,0,x'',0,0,0,0,'','','','','','','','','','','','',''")
        try database.run("INSERT INTO downloads_url_chains VALUES (51,0,?1)", [.blob(Data([0xFF, 0xFE]))])
        let harness = Harness(fixture)
        let summary = try await harness.importAll()
        #expect(summary.imported == [.unfinished: 5])
        #expect(summary.leftOut == [.unusable: 7])
        let jobs = await harness.inserter.jobs
        #expect(jobs.allSatisfy { $0.destinationDirectory == fixture.downloads }, "\(jobs.map(\.destinationDirectory))")
        #expect(Set(jobs.map(\.name)) == ["5", "6", "seven", "eight", "nine.exe"])
        #expect(jobs.first { $0.name == "5" }?.totalBytes == .max)
        #expect(try JSONEncoder().encode(jobs).count > 0)
    }

    /// A view or a trigger could be made to run for ever, or to look elsewhere.
    @Test func aViewInPlaceOfATableIsNotRead() async throws {
        try fixture.addBrowser(.chrome, profiles: ["Default": "A"])
        let database = try BrowserFixture.Database(fixture.history(.chrome))
        try database.run("CREATE VIEW downloads AS SELECT 1 AS id; CREATE TABLE downloads_url_chains (id, chain_index, url);")
        #expect(try await Harness(fixture).only().problem == .unknownFormat)
    }

    @Test func aLongHistoryIsReadQuicklyAndImportedInParts() async throws {
        try fixture.addChrome((0..<100_000).map {
            .init(state: .cancelled, links: ["https://files.example.com/page/\($0)", "https://files.example.com/file/\($0)"], target: "\($0).zip",
                  started: Date(timeIntervalSince1970: 1_700_000_000 + Double($0)))
        })
        let harness = Harness(fixture, limit: 300)
        let clock = ContinuousClock()
        var scan: BrowserScan.Profile?
        let time = try await clock.measure { scan = try await harness.only() }
        #expect(scan?.counts == [.cancelled: 100_000])
        // About a second alone; the bound allows for a debug build on a busy Mac.
        #expect(time < .seconds(30), "\(time)")
        print("100,000 rows scanned in \(time)")
        #expect(try await harness.importAll().leftOut == [.tooMany: 99_700])
        #expect(await harness.inserter.jobs.last?.name == "99999.zip", "the newest come first")
        #expect(try await harness.importAll().imported == [.cancelled: 300])
        #expect(await harness.inserter.jobs.count == 600)
    }

    @Test func rowsBeyondTheLimitAreCounted() throws {
        try fixture.addChrome((0..<10).map { .init(links: link("\($0)")) })
        let database = try HistoryDatabase(fixture.history(.chrome), temporaryDirectory: fixture.scratch)
        var read = 0
        #expect(try HistoryReader(database: database).forEach(limit: 4) { _ in read += 1 } == 6)
        #expect(read == 4)
    }

    @Test func aStatementThatTakesTooLongIsStopped() throws {
        try fixture.addChrome([])
        let database = try HistoryDatabase(fixture.history(.chrome), temporaryDirectory: fixture.scratch, timeLimit: .milliseconds(50))
        let endless = try database.prepare("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT count(*) FROM n")
        #expect(throws: HistoryProblem.tooSlow) { try endless.step() }
    }

    @Test func leftoversOfACrashAreRemoved() async throws {
        let old = fixture.scratch.appending(path: HistoryDatabase.folderPrefix + UUID().uuidString)
        let recent = fixture.scratch.appending(path: HistoryDatabase.folderPrefix + UUID().uuidString)
        let other = fixture.scratch.appending(path: HistoryDatabase.folderPrefix + "mine")
        for folder in [old, recent, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for folder in [old, other] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7_200)], ofItemAtPath: BrowserFixture.path(folder))
        }
        _ = try await Harness(fixture).importer.scan()
        #expect([old, recent, other].map { FileManager.default.fileExists(atPath: BrowserFixture.path($0)) } == [false, true, true])
    }

    @Test func theCopyIsPrivate() throws {
        try fixture.addChrome([])
        try withExtendedLifetime(HistoryDatabase(fixture.history(.chrome), temporaryDirectory: fixture.scratch)) { _ in
            let folder = try #require(try FileManager.default.contentsOfDirectory(at: fixture.scratch, includingPropertiesForKeys: nil).first)
            for (url, mode) in [(folder, 0o700), (folder.appending(path: "History"), 0o600)] {
                #expect(try FileManager.default.attributesOfItem(atPath: BrowserFixture.path(url))[.posixPermissions] as? Int == mode)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: BrowserFixture.path(fixture.scratch)).isEmpty)
    }

    // MARK: Cancelling

    @Test func cancellingAScanEndsIt() async throws {
        try fixture.addChrome([.init(state: .cancelled)])
        let harness = Harness(fixture)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await harness.importer.scan()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(harness.scratchIsEmpty)
    }

    @Test func cancellingAnImportLeavesNothingBehind() async throws {
        var second = try partial()
        try FileManager.default.copyItem(atPath: fixture.downloads + "/big.bin.crdownload", toPath: fixture.downloads + "/second.crdownload")
        (second.links, second.target, second.current) = (link("second"), "second", "second.crdownload")
        second.started += 60
        try fixture.writeFile("done.zip")
        try fixture.addChrome([try partial(), second, .init(links: link("done.zip"), target: "done.zip")])
        let before = try fixture.fingerprints()
        let harness = Harness(fixture)
        let task = Task {
            try await harness.importer.importDownloads(BrowserImportSelection(profiles: ["chrome/Default"])) {
                // By now the first partial file has been copied.
                if case .continuing("second", _) = $0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await harness.inserter.jobs.isEmpty)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: fixture.downloads)).contains { $0.hasSuffix(".macdmpart") })
        #expect(try fixture.fingerprints() == before)
        // It can be done again.
        #expect(try await harness.importAll().continued == 2)
    }

    // MARK: The extension

    @Test func theExtensionIsFoundByItsFolder() async throws {
        try fixture.addBrowser(.brave, profiles: ["Default": "A", "Profile 1": "B", "Profile 2": "C", "Profile 3": "D"])
        let folder = fixture.paths.webExtensionDirectory
        func write(_ entry: [String: Any], _ profile: String, _ file: String) throws {
            let root = ["extensions": ["settings": ["abc": entry, "other": ["path": "abc/1.0_0"]]]]
            try JSONSerialization.data(withJSONObject: root).write(to: fixture.profile(.brave, profile).appending(path: file))
        }
        let path = BrowserFixture.path(folder)
        try write(["path": path + "/", "disable_reasons": [Int]()], "Default", "Secure Preferences")
        try write(["path": path, "state": 0], "Profile 1", "Preferences")
        try write(["path": "/somewhere/else"], "Profile 2", "Preferences")
        try Data("nonsense".utf8).write(to: fixture.profile(.brave, "Profile 3").appending(path: "Preferences"))
        let before = try fixture.fingerprints()
        let detector = ExtensionDetector(supportDirectory: fixture.support, extensionFolder: folder)
        func states() async -> [ExtensionDetector.State] {
            var result: [ExtensionDetector.State] = []
            for profile in detector.browsers().flatMap(\.profiles) { result.append(await detector.state(of: profile)) }
            return result
        }
        #expect(await states() == [.loaded, .turnedOff, .notFound, .notFound])
        #expect(try fixture.fingerprints() == before)
        // It is looked at again once the browser has saved it.
        try write(["path": path], "Profile 2", "Preferences")
        #expect(await states() == [.loaded, .turnedOff, .loaded, .notFound])
    }
}
