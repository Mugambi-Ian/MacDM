import AppKit
import Foundation
import MacDMFeeds
import MacDMModels
import MacDMSearch
import MacDMTestSupport
import MacDMTorrent
import Synchronization
import Testing
@testable import MacDM

/// Another torrent client on this Mac, apart from the app under test.
final class OtherClient: Sendable {
    let folder: TemporaryDirectory
    let client: TorrentClient

    init() throws {
        let folder = try TemporaryDirectory()
        self.folder = folder
        try FileManager.default.createDirectory(at: folder.paths.defaultDownloadDirectory, withIntermediateDirectories: true)
        var settings = Settings(paths: folder.paths)
        settings.torrentPort = 0
        settings.torrentDHTEnabled = false
        settings.torrentPortForwarding = false
        client = TorrentClient(environment: TorrentEnvironment(
            paths: folder.paths, settings: { [settings] in settings }, network: .loopback(allowsHost: { LoopbackGuard.allows(host: $0) }),
            configureSession: { LoopbackGuard.install(in: $0) }))
    }

    var downloads: URL { folder.paths.defaultDownloadDirectory }

    private func job(_ fixture: TorrentFixture, _ policy: SeedPolicy) async throws -> Job {
        let preview = try await client.inspect(.file(fixture.metainfo))
        var state = preview.state
        state.seedPolicy = policy
        return Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
                   destinationDirectory: downloads.path(percentEncoded: false), totalBytes: preview.totalBytes, status: .running,
                   torrent: state)
    }

    /// Has the finished files and gives them to whoever asks.
    func seed(_ fixture: TorrentFixture) async throws {
        var job = try await job(fixture, .forever)
        job.finalPath = try fixture.write(to: downloads).path(percentEncoded: false)
        job.status = .completed
        let events = client.start(job, resume: true)
        Task { for await _ in events {} }
        for _ in 0..<3_000 {
            if await client.torrentSnapshot(job.id)?.phase == .seeding { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The other client never seeded")
    }

    /// Downloads the torrent and returns its files.
    func fetch(_ fixture: TorrentFixture) async throws -> URL? {
        for await event in client.start(try await job(fixture, .stopWhenComplete), resume: false) {
            switch event {
            case .finished(let finished): return URL(filePath: finished.partPath)
            case .failed(let error, _):
                Issue.record("\(error)")
                return nil
            default: break
            }
        }
        return nil
    }
}

extension TorrentFixture {
    func isComplete(at root: URL, skipping: Set<Int> = []) -> Bool {
        files.enumerated().allSatisfy { index, file in
            if file.isPadding || skipping.contains(index) { return true }
            return TorrentFixture.sha256(of: isSingleFile ? root : file.path.reduce(root) { $0.appending(path: $1) }) == file.content.sha256
        }
    }
}

extension LiveApp {
    /// A free port, and no DHT.
    func launchForTorrents(_ change: @escaping @Sendable (inout Settings) -> Void = { _ in }) async {
        await launch()
        model.updateSettings {
            $0.torrentPort = 0
            $0.torrentDHTEnabled = false
            $0.torrentPortForwarding = false
            change(&$0)
        }
        await model.settingsSave?.value
    }

    func form(_ request: AddRequest) -> AddForm {
        AddForm(request: request, defaultDirectory: model.settings.downloadDirectory)
    }

    /// Writes the `.torrent` file where the owner might have it.
    func torrentFile(_ fixture: TorrentFixture) throws -> URL {
        let file = temporary.url.appending(path: "\(UUID().uuidString).torrent")
        try fixture.metainfo.write(to: file)
        return file
    }

    func files(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path(directory))) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
}

/// Torrents through the whole app below its windows, with peers and trackers on this Mac only.
@MainActor
@Suite(.serialized)
struct TorrentAppTests {
    private static func album(_ tracker: TorrentTracker, name: String = "Album") -> TorrentFixture {
        .multiple(name, [.init(["one.bin"], size: 700_000, seed: 1), .init(["extra", "two.bin"], size: 900_001, seed: 2),
                         .init(["extra", "three.txt"], size: 1_234, seed: 3)],
                  pieceLength: 65_536, trackers: [[tracker.httpURL]])
    }

    private func magnet(_ fixture: TorrentFixture, _ tracker: String?) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "magnet"
        parts.queryItems = [URLQueryItem(name: "xt", value: "urn:btih:\(fixture.infoHashHex)"), URLQueryItem(name: "dn", value: "Shown name")]
            + (tracker.map { [URLQueryItem(name: "tr", value: $0)] } ?? [])
        return try #require(parts.url)
    }

    // MARK: The sheet, downloading, seeding

    @Test func aTorrentFileFromTheSheetDownloadsAndSeedsToAnother() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .forever }

        let form = app.form(AddRequest(urls: [try app.torrentFile(fixture)], origin: .dragDrop))
        #expect(form.torrentURL != nil && form.probeTarget == nil)
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        #expect(form.torrent.status == .ready && form.torrent.name == "Album")
        #expect(form.torrent.totalBytes == 1_601_235 && form.torrent.files.selectedBytes == 1_601_235)
        #expect(form.torrent.files.tree.map(\.name) == ["extra", "one.bin"])
        #expect(await form.submit(form.drafts(), to: app.model.queue))
        form.torrent.close(app.model.queue)

        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        await app.waitFor(.completed, id)
        let job = try #require(app.job(id))
        #expect(job.name == "Album" && job.kind == .torrent && job.lastError == nil)
        #expect(fixture.isComplete(at: URL(filePath: try #require(job.finalPath))))

        // It seeds, as a completed download that holds no slot.
        await app.wait { app.model.boxes[id]?.row.torrent?.phase == .seeding }
        await app.wait { app.model.summary.seeding == 1 && app.model.summary.running == 0 }
        #expect(app.job(id)?.isSeeding == true && app.model.boxes[id]?.row.statusNote?.hasPrefix("Seeding") == true)
        app.model.rebuild()
        app.model.sidebar = .seeding
        #expect(app.model.visible.map(\.id) == [id])
        await seeder.client.shutDown()

        let second = try OtherClient()
        let received = try #require(try await second.fetch(fixture))
        #expect(fixture.isComplete(at: received))
        await app.wait { (app.model.boxes[id]?.row.uploaded ?? 0) >= 1_601_235 }

        // Stopped and started again by the owner.
        app.model.perform(.stopSeeding, on: [id])
        await app.wait { app.job(id)?.torrent?.seeding == .stopped(.byOwner) && app.model.boxes[id]?.row.torrent == nil }
        #expect(app.status(id) == .completed)
        app.model.perform(.startSeeding, on: [id])
        await app.wait { app.model.boxes[id]?.row.torrent?.phase == .seeding }
        await second.client.shutDown()
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    /// The tracker's address is plain HTTP, in a process that App Transport Security applies to.
    @Test func anHTTPTrackerWorksInTheAppProcess() async throws {
        #expect(ProcessInfo.processInfo.processName == "MacDM")
        let tracker = try await TorrentTracker.start()
        #expect(tracker.httpURL.hasPrefix("http://127.0.0.1"))
        let fixture = TorrentFixture.single("one.bin", size: 300_000, trackers: [[tracker.httpURL]])
        let app = try LiveApp()
        await app.launchForTorrents()
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual))
        await app.wait { tracker.announces().contains { $0.protocol == "http" && $0.infoHash == fixture.infoHashHex } }
        app.model.perform(.pause, on: [id])
        await app.waitFor(.paused, id)
        await app.quit()
    }

    @Test func onlyTheChosenFilesAreDownloaded() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .stopWhenComplete }

        let form = app.form(AddRequest(urls: [try app.torrentFile(fixture)]))
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        let files = form.torrent.files
        files.setAll(wanted: false)
        #expect(!form.canAdd && form.drafts().isEmpty)
        files.setWanted(true, try #require(files.tree.first { $0.name == "one.bin" }))
        #expect(form.canAdd && files.selectedBytes == 700_000)
        #expect(await form.submit(form.drafts(), to: app.model.queue))
        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        await app.waitFor(.completed, id)
        let root = URL(filePath: try #require(app.job(id)?.finalPath))
        #expect(app.job(id)?.totalBytes == 700_000)
        #expect(fixture.isComplete(at: root, skipping: [1, 2]))
        #expect(app.files(in: root) == ["one.bin"])
        await seeder.client.shutDown()
        await app.quit()
    }

    @Test func pauseQuitRelaunchResume() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("film.bin", size: 6_000_000, seed: 4, pieceLength: 65_536, trackers: [[tracker.httpURL]])
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .stopWhenComplete }
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual, speedLimit: 1_000_000))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > 500_000 }
        app.model.perform(.pause, on: [id])
        await app.waitFor(.paused, id)
        let received = try #require(app.job(id)?.receivedBytes)
        #expect(received > 0 && received < 6_000_000)
        await app.quit()

        await app.launch()
        await app.wait { app.job(id)?.status == .paused }
        #expect((app.job(id)?.receivedBytes ?? 0) >= received)
        app.model.update(id, .speedLimit(nil))
        app.model.perform(.resume, on: [id])
        await app.waitFor(.completed, id)
        #expect(fixture.isComplete(at: URL(filePath: try #require(app.job(id)?.finalPath))))
        // What was there before is not fetched again.
        #expect((app.job(id)?.torrent?.downloadedBytes ?? .max) <= 6_000_000)
        await seeder.client.shutDown()
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func removingWithDataLeavesNothing() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .forever }
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual))
        await app.waitFor(.completed, id)
        await app.wait { app.model.boxes[id]?.row.torrent?.phase == .seeding }
        #expect(app.files(in: app.paths.torrentsDirectory).contains { $0.hasPrefix(fixture.infoHashHex) })
        let path = try #require(app.job(id)?.finalPath)

        app.model.perform(.removeAndDelete, on: [id])
        let removal = try #require(app.model.fileRemoval)
        await app.model.confirmRemoveAndDelete(removal)
        await app.wait { app.model.boxes.isEmpty }
        // Through the client, which knows what is the torrent's.
        #expect(app.system.recycled.isEmpty && !FileManager.default.fileExists(atPath: path))
        #expect(app.files(in: app.actions.trash).count == 1)
        await app.wait { !app.files(in: app.paths.torrentsDirectory).contains { $0.hasPrefix(fixture.infoHashHex) } }

        // An unfinished one takes its partial files along.
        let other = TorrentFixture.multiple("Half", [.init(["a.bin"], size: 4_000_000, seed: 8), .init(["b.bin"], size: 10, seed: 9)],
                                            pieceLength: 65_536, trackers: [[tracker.httpURL]])
        try await seeder.seed(other)
        let half = try await app.add(JobDraft(url: try app.torrentFile(other), origin: .manual, speedLimit: 500_000))
        await app.wait { (app.model.boxes[half]?.row.received ?? 0) > 0 }
        app.model.requestRemove([half])
        app.model.confirmRemove(try #require(app.model.removal), keepPartFiles: false)
        await app.wait { app.model.boxes.isEmpty }
        await app.wait { !app.files(in: app.paths.defaultDownloadDirectory).contains { $0.hasPrefix("Half") } }
        await seeder.client.shutDown()
        await app.quit()
    }

    /// Left behind by a crash: files that belong to no download.
    @Test func filesOfNoJobAreDeletedAtLaunch() async throws {
        let app = try LiveApp()
        let kept = TorrentFixture.single("kept.bin", size: 10)
        await app.launchForTorrents()
        _ = try await app.add(JobDraft(url: try app.torrentFile(kept), origin: .manual, startPaused: true))
        await app.quit()
        let orphan = app.paths.torrentsDirectory.appending(path: "\(String(repeating: "ab", count: 20)).torrent")
        try Data("x".utf8).write(to: orphan)
        await app.launch()
        await app.wait { !FileManager.default.fileExists(atPath: app.path(orphan)) }
        #expect(app.files(in: app.paths.torrentsDirectory).contains { $0.hasPrefix(kept.infoHashHex) })
        await app.quit()
    }

    // MARK: Magnet links

    @Test func aMagnetLinkShowsItsFilesAndCompletes() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .stopWhenComplete }
        let link = try magnet(fixture, tracker.httpURL)

        let form = app.form(AddRequest(urls: [link], origin: .clipboard))
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        #expect(form.torrent.status == .ready && form.torrent.name == "Album")
        #expect(form.torrent.files.files.map(\.length) == [700_000, 900_001, 1_234])
        // Nothing is left of the look, and there is no job yet.
        #expect(app.model.boxes.isEmpty && app.files(in: app.paths.incomingTorrentsDirectory).isEmpty)
        #expect(await form.submit(form.drafts(), to: app.model.queue))
        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        await app.waitFor(.completed, id)
        #expect(app.job(id)?.name == "Album" && app.job(id)?.magnetLink == link.absoluteString)
        #expect(fixture.isComplete(at: URL(filePath: try #require(app.job(id)?.finalPath))))
        await seeder.client.shutDown()
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    /// Added while peers are still being asked: the job takes over.
    @Test func aMagnetLinkCanBeAddedWithoutWaiting() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .stopWhenComplete }
        let form = app.form(AddRequest(urls: [try magnet(fixture, tracker.httpURL)]))
        let look = Task { await form.runTorrent(app.model.queue, existing: app.model.torrentJob) }
        await app.wait { form.torrent.status == .gettingInformation }
        #expect(form.canAdd)
        #expect(await form.submit(form.drafts(), to: app.model.queue))
        look.cancel()
        await look.value
        form.torrent.close(app.model.queue)
        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        #expect(app.job(id)?.name == "Shown name")
        await app.wait { app.model.boxes[id]?.row.torrent?.phase == .gettingMetadata }
        #expect(app.model.boxes[id]?.row.statusNote == "Getting torrent information…")

        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        app.model.perform(.pause, on: [id])
        await app.waitFor(.paused, id)
        app.model.perform(.resume, on: [id])
        await app.waitFor(.completed, id)
        // The torrent's own name takes the place of the link's.
        #expect(app.job(id)?.name == "Album" && app.job(id)?.torrent?.files.count == 3)
        #expect(fixture.isComplete(at: URL(filePath: try #require(app.job(id)?.finalPath))))
        await seeder.client.shutDown()
        await app.quit()
    }

    /// A web page can open a magnet link, and must not make MacDM contact anybody.
    @Test func aMagnetLinkFromAWebPageAsksNobody() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let app = try LiveApp()
        await app.launchForTorrents()
        _ = try await app.startServices()
        app.hub.open([try magnet(fixture, tracker.httpURL)])
        await app.wait { app.model.addRequest != nil }
        let request = try #require(app.model.addRequest)
        #expect(request.origin == .urlScheme)
        let form = app.form(request)
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        #expect(form.torrent.status == .nameOnly && form.torrent.name == "Shown name" && form.canAdd)
        #expect(tracker.announces().isEmpty && app.model.boxes.isEmpty)
        await app.quit()
    }

    @Test func T22_theSameTorrentAgainOffersToMergeItsTrackers() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.album(tracker)
        let app = try LiveApp()
        await app.launchForTorrents()
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual, startPaused: true))
        await app.wait { app.model.boxes[id] != nil }
        let form = app.form(AddRequest(urls: [try magnet(fixture, "http://127.0.0.1:9/announce")]))
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        #expect(form.torrent.existing == id && form.torrent.status == .ready)
        #expect(await form.submit(form.drafts(), to: app.model.queue) == false)
        #expect(form.duplicates.map(\.existing) == [id])
        await app.wait { app.job(id)?.torrent?.trackers.count == 2 }
        #expect(app.model.boxes.count == 1 && tracker.announces().isEmpty)
        await app.quit()
    }

    // MARK: Every way in

    @Test func captureFeedSearchClipboardIntentAndWebLinksBecomeTorrentJobs() async throws {
        let app = try LiveApp()
        // Nothing starts: this is about what the jobs become.
        await app.launchForTorrents { $0.torrentSeedPolicy = .stopWhenComplete }
        let browser = try await app.startServices()
        await app.model.queue.pauseAll()
        func fixture(_ name: String, _ seed: Int) -> TorrentFixture { .single(name, size: 1_000, seed: seed) }
        func job(_ fixture: TorrentFixture) -> Job? { app.model.torrentJob(TorrentState(infoHash: fixture.infoHashHex)).flatMap(app.job) }

        let captured = fixture("captured.bin", 1)
        let answer = try await browser.capture(try magnet(captured, nil), ["kind": "torrent"])
        #expect(answer.status == 201 && answer.ids("ids").count == 1)
        await app.wait { job(captured)?.kind == .torrent }
        #expect(job(captured)?.origin == .browser(name: "Chrome"))

        // A web address of a torrent file, from the browser and from a feed.
        let fromPage = fixture("page.bin", 2), fromFeed = fixture("feed.bin", 3), found = fixture("found.bin", 4)
        let server = try await ScriptedSource.start { request in
            switch request.path {
            case "/page": ScriptedSource.Reply(headers: ["Content-Type": "application/x-bittorrent"], body: fromPage.metainfo)
            case "/feed.torrent": ScriptedSource.Reply(headers: ["Content-Type": "application/x-bittorrent"], body: fromFeed.metainfo)
            case "/found.torrent": ScriptedSource.Reply(headers: ["Content-Type": "application/x-bittorrent"], body: found.metainfo)
            case "/feed.xml": .text("""
                <?xml version="1.0"?><rss version="2.0"><channel><title>Torrents</title><item><title>One</title><guid>1</guid>
                <enclosure url="/feed.torrent" type="application/x-bittorrent" length="1"/></item></channel></rss>
                """)
            default: .text("""
                <?xml version="1.0"?><rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed"><channel><title>S</title>
                <item><title>Found</title><size>5</size><enclosure url="/found.torrent" type="application/x-bittorrent"/></item></channel></rss>
                """)
            }
        }
        _ = try await browser.capture(server.baseURL.deletingLastPathComponent().appending(path: "page"), ["kind": "torrent"])
        await app.wait { job(fromPage)?.name == "page.bin" }

        let feeds = try #require(app.model.feeds)
        let feedURL = server.baseURL.deletingLastPathComponent().appending(path: "feed.xml")
        feeds.presentAdd(feedURL)
        await feeds.save(try #require(feeds.editor))
        let feed = try #require(feeds.feeds.first)
        await app.wait { feeds.items[feed.id]?.count == 1 }
        feeds.download([try #require(feeds.items[feed.id]?.first)])
        await app.wait { job(fromFeed)?.kind == .torrent }

        // A search result: with Option straight away, otherwise through the sheet.
        let sources = try #require(app.model.searchSettings), search = try #require(app.model.search)
        sources.presentAdd()
        let source = try #require(sources.editor)
        (source.name, source.address) = ("Local", server.baseURL.absoluteString)
        await sources.save(source)
        #expect(app.model.settings.searchSources.count == 1)
        await search.reloadSources()
        search.query = "found"
        await search.search()?.value
        let row = try #require(search.rows.first)
        await search.download([row.id], immediately: false).value
        let request = try #require(app.model.addRequest)
        app.model.addRequest = nil
        let form = app.form(request)
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        #expect(form.torrent.status == .ready && form.torrent.name == "found.bin")
        // The file that search stored is gone; the preview has its own copy, until the sheet closes.
        #expect(app.files(in: app.paths.incomingTorrentsDirectory).isEmpty)
        form.torrent.close(app.model.queue)
        await app.wait { !app.files(in: app.paths.torrentsDirectory).contains { $0.hasPrefix(found.infoHashHex) } }
        await search.download([row.id], immediately: true).value
        await app.wait { job(found) != nil }
        #expect(app.files(in: app.paths.incomingTorrentsDirectory).isEmpty)

        // App Intents, and pasted text.
        let intended = fixture("intent.bin", 5), pasted = fixture("pasted.bin", 6)
        let added = try await IntentActions(model: app.model).add(try magnet(intended, nil))
        #expect(added.name == "Shown name")
        app.system.pasteboard = "Look: \(try magnet(pasted, "http://127.0.0.1:9/announce").absoluteString)"
        app.model.addFromClipboard()
        #expect(app.model.addRequest?.urls == [try magnet(pasted, "http://127.0.0.1:9/announce")])
        app.model.addRequest = nil
        app.model.receive([try magnet(pasted, nil)], origin: .dragDrop, immediately: true)
        await app.wait { job(pasted) != nil }
        #expect(app.model.boxes.values.allSatisfy { $0.row.job.kind == .torrent })
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func aMagnetOnTheClipboardIsOffered() async throws {
        let app = try LiveApp()
        await app.launchForTorrents()
        let pasteboard = SpyPasteboard(), time = ManualDesktopClock()
        app.model.installDesktop(DesktopDependencies(
            pasteboard: pasteboard, notifications: FakeCentre(), dockTile: FakeDockTile(), loginItem: FakeLoginItem(), clock: time.clock))
        let desktop = try #require(app.model.desktop)
        desktop.activate = {}
        await desktop.watcher.poll()
        let fixture = TorrentFixture.single("c.bin", size: 100)
        pasteboard.copy(try magnet(fixture, "http://127.0.0.1:9/announce").absoluteString)
        await desktop.watcher.poll()
        #expect(desktop.offer?.offer.fileName == "Shown name")
        await desktop.acceptOffer()
        await app.wait { app.model.torrentJob(TorrentState(infoHash: fixture.infoHashHex)) != nil }
        await app.quit()
    }

    // MARK: Safety

    /// Peers, trackers, the DHT, and the router see this Mac: development must not reach them.
    @Test func onlyANormalReleaseLaunchMayReachTheInternet() {
        func access(_ environment: [String: String], debug: Bool = false) -> TorrentAccess {
            .decide(environment: environment, isDebugBuild: debug)
        }
        #expect(access([:]) == .internet)
        #expect(access([:], debug: true) == .thisMacOnly)
        for variable in [SystemHooks.variable: "1", "XCTestConfigurationFilePath": "/x", "XCTestBundlePath": "/x",
                         AppPaths.dataDirectoryVariable: "/x", AppPaths.hyperDMDirectoryVariable: "/x"] {
            #expect(access([variable.key: variable.value]) == .thisMacOnly)
        }
        // This process, whatever is asked for.
        #expect(TorrentAccess.decide() == .thisMacOnly)
        for access in [TorrentAccess.internet, .thisMacOnly] {
            let policy = access.policy
            #expect(policy.loopbackOnly)
            for host in ["tracker.example.com", "192.168.1.1", "10.0.0.1", "8.8.8.8", "127.0.0.1.example.com", "127.1.example", "127.0.0"] {
                #expect(!policy.allowsHost(host))
            }
            #expect(policy.allowsHost("127.0.0.1") && policy.allowsHost("localhost"))
        }
    }

    @Test func theAppRegistersMagnetLinksAndTorrentFilesAsAViewer() throws {
        let types = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        let magnet = try #require(types.first { ($0["CFBundleURLSchemes"] as? [String]) == ["magnet"] })
        #expect(magnet["CFBundleTypeRole"] as? String == "Viewer")
        let documents = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        let torrent = try #require(documents.first { ($0["LSItemContentTypes"] as? [String]) == ["org.bittorrent.torrent"] })
        #expect(torrent["CFBundleTypeRole"] as? String == "Viewer" && torrent["LSHandlerRank"] as? String == "Alternate")
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String
            == "MacDM asks your router to forward a port so other BitTorrent users can connect to you.")
    }
}

/// What follows a download, on the real stack.
@MainActor
@Suite(.serialized)
struct AfterDownloadWiringTests {
    @Test func anExpectedHashIsVerifiedMismatchedAndKeptAnyway() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        app.model.updateSettings { $0.verifyChecksums = true }
        let size: Int64 = 400_000
        let good = RangeContent(seed: 5, size: size).sha256
        func add(_ name: String, _ hash: String) async throws -> Job.ID {
            let form = app.form(AddRequest(urls: [server.url(name, size: size, seed: 5)]))
            form.sha256 = hash
            let before = Set(app.model.boxes.keys)
            #expect(await form.submit(form.drafts(), to: app.model.queue))
            await app.wait { app.model.boxes.count == before.count + 1 }
            return try #require(app.model.boxes.keys.first { !before.contains($0) })
        }
        let right = try await add("right.bin", good)
        await app.waitFor(.completed, right)
        #expect(app.job(right)?.verification == .passed)

        let wrong = try await add("wrong.bin", String(repeating: "0", count: 64))
        await app.waitFor(.failed, wrong)
        #expect(app.job(wrong)?.isChecksumMismatch == true)
        #expect(app.model.items(for: [wrong]).allSatisfy { JobAction.keepAnyway.isEnabled(for: [$0]) })
        app.model.perform(.keepAnyway, on: [wrong])
        await app.waitFor(.completed, wrong)
        #expect(try sha256(try #require(app.job(wrong)?.finalPath)) == good)
        if case .failed = app.job(wrong)?.verification {} else { Issue.record("The mismatch was forgotten") }
        await app.quit()
    }

    nonisolated static let sevenZip = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"].first(where: FileManager.default.isExecutableFile)

    @Test(.enabled(if: sevenZip != nil, "7zz is not installed"))
    func aMultiPartSetExtractsAfterItsLastPart() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        app.model.updateSettings { $0.autoExtract = true }
        let centre = FakeCentre(), time = ManualDesktopClock()
        app.model.installDesktop(DesktopDependencies(
            pasteboard: SpyPasteboard(), notifications: centre, dockTile: FakeDockTile(), loginItem: FakeLoginItem(), clock: time.clock))
        _ = try await app.startServices()

        let content = RangeContent(seed: 3, size: 250_000).data(0..<250_000)
        let source = app.temporary.url.appending(path: "payload.bin")
        try content.write(to: source)
        let status = try await run(try #require(Self.sevenZip), ["a", "-mx=0", "-v100k",
            app.path(server.staticDirectory.appending(path: "set.7z")), app.path(source)])
        #expect(status == 0)
        let parts = app.files(in: server.staticDirectory).filter { $0.hasPrefix("set.7z.") }
        #expect(parts.count == 3)
        let ids = try #require(await app.model.queue.submit(parts.map { JobDraft(url: server.staticURL($0), origin: .manual) })
            .map(\.addedID) as? [Job.ID])
        for id in ids { await app.waitFor(.completed, id) }
        let folder = app.paths.defaultDownloadDirectory
        func extracted() -> URL? {
            FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
                .first { $0.lastPathComponent == "payload.bin" }
        }
        await app.wait { extracted() != nil }
        #expect(try Data(contentsOf: try #require(extracted())) == content)
        // Extracted once, and every part's row says so.
        for id in ids {
            await app.wait { app.job(id)?.extraction?.folder != nil }
            #expect(app.job(id)?.extraction?.problem == nil)
        }
        // Notified once, through the post-processor's own stream.
        for _ in 0..<500 where centre.posted.isEmpty || !centre.posted.contains(where: { $0.title.contains("Extracted") || $0.body.contains("Extracted") }) {
            await time.settle()
            await app.model.desktop?.notifications.settle()
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(centre.posted.count { $0.title.contains("Extracted") || $0.body.contains("Extracted") } == 1)
        await app.quit()
    }

    private func run(_ tool: String, _ arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}
