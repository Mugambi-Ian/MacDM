import AppKit
import Foundation
import MacDMImport
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import MacDMTorrent
import SwiftUI
import Testing
@testable import MacDM

/// Pictures of every view, in light and dark. Not part of a normal run: see `PictureCamera`.
@MainActor
@Suite(.serialized, .enabled(if: PictureCamera.folder != nil))
struct ViewPictures {
    typealias Camera = PictureCamera

    private func window(_ model: AppModel) -> MainWindow { MainWindow(model: model, toolbarID: Camera.toolbarPrefix + UUID().uuidString) }

    // MARK: Main window

    @Test func mainWindow() async throws {
        let empty = PictureStage()
        try await Camera.take("main-empty", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: empty.model))) { window(empty.model) }
        let full = PictureStage.full()
        full.model.selection = [full.job("Workshop Image 14.2.iso").id]
        try await Camera.take("main-mixed", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: full.model))) { window(full.model) }
        let compact = PictureStage { $0.compactRows = true }
        PictureSamples.fill(compact.model)
        try await Camera.take("main-compact", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: compact.model))) { window(compact.model) }
        try await Camera.take("sidebar-filled", width: 200, height: .fixed(560)) { Sidebar(model: full.model) }
        // The same downloads under the folders they are saved in.
        let tree = PictureStage.full()
        let places = ["Lecture 07 – Tides and Harbours.mp4": "Video/Lectures", "Survey Data.csv": "Documents", "Annual Report.pdf": "Documents",
                      "Old Catalogue.pdf": "Documents", "Map Tiles North.zip": "Archives/Maps/North", "Typefaces.zip": "Archives/Fonts"]
        for (name, place) in places {
            var job = tree.job(name)
            job.destinationDirectory = "\(PictureSamples.folder)/\(place)"
            if job.finalPath != nil { job.finalPath = "\(job.destinationDirectory)/\(name)" }
            tree.model.handle(.jobChanged(job))
        }
        tree.model.rebuild()
        tree.model.listStyle = .tree
        tree.model.setExpanded(false, try #require(tree.model.folders.values.first { $0.title == "Documents" }))
        tree.model.tableSelection = [try #require(tree.model.folders.values.first { $0.title == "Archives" }).id]
        try await Camera.take("main-tree", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: tree.model))) { window(tree.model) }
        // A folder that the owner made in the tree, still empty.
        tree.model.noteFolder("\(PictureSamples.folder)/Archives/Games")
        tree.model.tableSelection = [FolderTree.id(ofFolder: "\(PictureSamples.folder)/Archives/Games")]
        try await Camera.take("main-tree-new-folder", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: tree.model))) { window(tree.model) }
        // Those whose file is gone, in the list of their own.
        let gone = PictureStage.full()
        (gone.model.system as? FakeSystem)?.gone = ["Annual Report.pdf", "Typefaces.zip"].reduce(into: []) {
            $0.formUnion([gone.job($1).finalPath, gone.job($1).extraction?.folder].compactMap { $0 })
        }
        await gone.model.checkFiles()
        try await Camera.take("main-without-deleted", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: gone.model))) { window(gone.model) }
        gone.model.sidebar = .deleted
        try await Camera.take("main-deleted", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: gone.model))) { window(gone.model) }
        try await Camera.take("statusbar-filled", width: 800, height: .own) { StatusBar(model: full.model) }
    }

    // MARK: Details

    @Test func details() async throws {
        let stage = PictureStage.full()
        for status in JobStatus.allCases {
            let error: EngineError? = status == .failed ? .linkExpired(host: "files.example.com") : nil
            let job = PictureSamples.job("Workshop \(status.rawValue.capitalized).iso", status, 20, total: 4_812_000_000, received: status == .processing ? 4_812_000_000 : 2_100_000_000, error: error)
            stage.model.handle(.jobChanged(job))
            if status == .running { minute(of: job, stage, at: 0.61, 24_600_000) }
            if status == .waiting { stage.model.handle(.activity(job.id, JobActivity(waitReason: .network))) }
            if status == .processing { stage.model.handle(.activity(job.id, JobActivity(stage: .extracting, stageFraction: 0.4))) }
            try await details("details-\(status.rawValue)", job, stage)
        }
        let film = stage.job(PictureSamples.torrentName)
        minute(of: film, stage, at: 0.6, 6_300_000)
        try await details("details-torrentDownloading", film, stage)
        try await details("details-torrentSeeding", stage.job("Open Course Library"), stage)
        try await details("details-notExtracted", stage.job("Photo Set.rar"), stage)
    }

    private func minute(of job: Job, _ stage: PictureStage, at fraction: Double, _ speed: Double) {
        for second in 0..<60 {
            stage.clock.advance(.seconds(1))
            stage.model.handle(.progress(PictureSamples.progress(job, fraction, speed: speed * (0.85 + 0.15 * sin(Double(second) / 6)))))
            stage.model.flushPending()
        }
    }

    private func details(_ name: String, _ job: Job, _ stage: PictureStage) async throws {
        stage.model.rebuild()
        stage.model.flushPending()
        let box = try #require(stage.model.boxes[job.id])
        try await Camera.take(name, width: 380) { DetailsView(model: stage.model, box: box) }
    }

    // MARK: Adding

    @Test func addSheet() async throws {
        let stage = PictureStage()
        func take(_ state: String, _ links: [String], advanced: Bool = false) async throws {
            let urls = links.compactMap(URL.init(string:))
            try await Camera.take("add-\(state)", width: 540, then: { try? await Task.sleep(for: .milliseconds(700)) }) {
                AddSheet(model: stage.model, request: AddRequest(urls: urls), showsAdvanced: advanced)
            }
        }
        let link = "https://files.example.com/pub/Workshop-Image-14.2.iso"
        try await take("empty", [])
        try await take("link", [link])
        try await take("links", [link, "https://mirror.example.org/pub/Workshop-Image-14.2.iso", "https://files.example.com/pub/Notes.pdf"])
        try await take("torrent", ["file:///nonexistent/Archive.torrent"])
        try await take("magnet", ["magnet:?xt=urn:btih:\(PictureSamples.hash)&dn=Archive"])
        try await take("advanced", [link], advanced: true)
        try await take("torrentAdvanced", ["file:///nonexistent/Archive.torrent"], advanced: true)
    }

    // MARK: Torrents

    @Test func inspector() async throws {
        let stage = PictureStage.full()
        let inspector = stage.inspector()
        let id = stage.job(PictureSamples.torrentName).id
        for tab in InspectorTab.allCases where tab != .speed {
            try await Camera.take("inspector-\(tab.rawValue)", width: 760, height: .fixed(520)) {
                InspectorContent(inspector: inspector, tab: .constant(tab))
            }
        }
        inspector.peerSelection = Set(inspector.peers.rows.prefix(1).map(\.id))
        try await Camera.take("inspector-peersSelected", width: 760, height: .fixed(520)) {
            InspectorContent(inspector: inspector, tab: .constant(.peers))
        }
        try await Camera.takeSheet("alert-banPeer", then: { inspector.askToBan(inspector.peerSelection) }) {
            InspectorContent(inspector: inspector, tab: .constant(.peers))
        }
        inspector.peerBan = nil
        inspector.trackerSelection = Set(inspector.trackers.rows.filter { $0.value.state == .refused }.map(\.id))
        try await Camera.take("inspector-trackersNotAsked", width: 760, height: .fixed(520)) {
            InspectorContent(inspector: inspector, tab: .constant(.trackers))
        }
        inspector.trackerSelection = []
        for (name, address, port) in [("empty", "", ""), ("filled", "203.0.113.7", "6881"), ("invalid", "peer.example.com", "6881")] {
            var entry = PeerEntry()
            (entry.address, entry.port) = (address, port)
            try await Camera.take("addPeer-\(name)", width: 400) { AddPeerSheet(inspector: inspector, entry: entry) }
        }
        inspector.fileSearch = "film"
        try await Camera.take("inspector-filesSearch", width: 760, height: .fixed(520)) {
            InspectorContent(inspector: inspector, tab: .constant(.files))
        }
        inspector.fileSearch = "nothing like this"
        try await Camera.take("inspector-filesNoMatch", width: 760, height: .fixed(520)) {
            InspectorContent(inspector: inspector, tab: .constant(.files))
        }
        // Half an hour of speeds.
        let clock = ManualNow()
        let timed = AppModel(services: AppServices(queue: stage.queue, settings: SampleSettingsStore(Settings())), defaults: nil,
                             system: FakeSystem(), now: { clock.instant })
        PictureSamples.fill(timed)
        let job = try #require(timed.boxes.values.first { $0.row.job.name == PictureSamples.torrentName }).row.job
        for step in 0..<360 {
            clock.advance(.seconds(5))
            let speed = 5_000_000 + 1_800_000 * sin(Double(step) / 18) + 500_000 * cos(Double(step) / 5)
            timed.handle(.progress(PictureSamples.progress(job, 0.6, speed: speed)))
            timed.flushPending()
            timed.handle(.activity(job.id, PictureSamples.activity(.downloading, up: 400_000 + 250_000 * cos(Double(step) / 25))))
        }
        timed.selection = [job.id]
        let speeds = InspectorModel(app: timed)
        speeds.show(job.id)
        speeds.apply(PictureSamples.snapshot(job))
        try await Camera.take("inspector-speed", width: 760, height: .fixed(520)) {
            InspectorContent(inspector: speeds, tab: .constant(.speed))
        }
        stage.model.selection = []
        #expect(stage.model.boxes[id] != nil)
        try await Camera.take("inspector-nothing", width: 760, height: .fixed(520)) {
            InspectorContent(inspector: InspectorModel(app: stage.model), tab: .constant(.general))
        }
        try await Camera.take("addTrackers-empty", width: 460) { AddTrackersSheet(inspector: inspector) }
        try await Camera.take("peerFlags-legend", width: 360) { PeerFlagLegend() }
    }

    @Test func createTorrent() async throws {
        let stage = PictureStage()
        func form(_ fill: Bool) -> CreateTorrentForm {
            let form = CreateTorrentForm(queue: stage.queue)
            guard fill else { return form }
            form.source = URL(filePath: "/Users/sample/Movies/\(PictureSamples.torrentName)")
            form.trackers = "https://tracker.example.com/announce\n\nudp://backup.example.com:6969/announce"
            form.webSeeds = "https://mirror.example.com/films/"
            form.comment = "Scans of films whose copyright has ended."
            return form
        }
        try await Camera.take("createTorrent-empty", width: 540) { CreateTorrentSheet(model: stage.model, form: form(false)) }
        try await Camera.take("createTorrent-filled", width: 540) { CreateTorrentSheet(model: stage.model, form: form(true)) }
        var current: CreateTorrentForm?
        try await Camera.take("createTorrent-creating", width: 540, then: {
            await current?.summarize()
            current?.create(URL(filePath: "/nonexistent/Archive.torrent"))
        }) {
            let new = form(true)
            current?.cancel()
            current = new
            return CreateTorrentSheet(model: stage.model, form: new)
        }
        current?.cancel()
    }

    @Test func prompts() async throws {
        let stage = PictureStage.full()
        let image = stage.job("Workshop Image 14.2.iso").id, film = stage.job(PictureSamples.torrentName).id
        let kinds: [(String, Prompt.Kind, Job.ID)] = [
            ("updateLink", .updateLink, image), ("addMirror", .addMirror, image), ("speedLimit", .speedLimit, image),
            ("torrentFiles", .torrentFiles, film), ("verify", .verify, stage.job("Annual Report.pdf").id), ("uploadLimit", .uploadLimit, film),
            ("renameTorrent", .rename, film), ("rename", .rename, image),
        ]
        for (name, kind, id) in kinds {
            try await Camera.take("prompt-\(name)", width: 460) { PromptSheet(model: stage.model, prompt: Prompt(kind: kind, ids: [id])).fixedSize() }
        }
        for (name, kind) in [("newFolder", Prompt.Kind.newFolder), ("renameFolder", .renameFolder)] {
            try await Camera.take("prompt-\(name)", width: 460) {
                PromptSheet(model: stage.model, prompt: Prompt(kind: kind, ids: [], folder: "\(PictureSamples.folder)/Archives")).fixedSize()
            }
        }
    }

    // MARK: Settings

    @Test func settings() async throws {
        func morning() -> TimeOfDay { TimeOfDay(hour: 1, minute: 0)! }
        let stage = PictureStage {
            $0.scheduleWindows = [ScheduleWindow(start: morning(), end: TimeOfDay(hour: 7, minute: 30)!)]
            $0.bandwidthWindows = [BandwidthWindow(days: [.monday, .tuesday, .wednesday, .thursday, .friday],
                                                   start: TimeOfDay(hour: 9, minute: 0)!, end: TimeOfDay(hour: 17, minute: 0)!, limit: 2_000_000)]
            $0.torrentWatchFolder = "/Users/sample/Torrents"
            $0.proxy = "socks5://proxy.example.com:1080"
            $0.torrentUseProxy = true
            $0.torrentBlocklistEnabled = true
            $0.torrentBlocklistURL = "https://lists.example.com/ranges.gz"
            $0.captureBlockedSites = ["intranet.example.com"]
            $0.autoExtract = true
            $0.postCommand = PostCommand(text: "/usr/bin/say \"Done\"", enabled: true)
        }
        stage.model.watchFolderFailed(WatchFolderProblem(fileName: "Broken.torrent", error: EngineError.invalidTorrent("x").jobError()))
        let model = stage.model
        let capture = FakeCapture()
        await capture.see("Chrome", at: Date.now.addingTimeInterval(-240))
        func take(_ name: String, _ view: @MainActor () -> some View) async throws {
            try await Camera.take("settings-\(name)", width: 760, height: .whole(startingAt: 500), view)
        }
        try await take("general") { GeneralSettingsView(model: model) }
        try await take("downloads") { DownloadsSettingsView(model: model) }
        try await take("speed") { SpeedScheduleSettingsView(model: model) }
        try await take("torrents") { TorrentSettingsView(model: model) }
        try await take("capture") { CaptureSettingsView(model: model, control: capture) }
        try await take("notifications") { NotificationSettingsView(model: model) }
        try await take("afterDownload") { AfterDownloadSettingsView(model: model) }
        try await take("hyperDM") { HyperDMSettingsView(model: model) }
        try await take("advanced") { AdvancedSettingsView(model: model) }
    }

    // MARK: Import

    @Test func importing() async throws {
        let model = PictureStage().model
        let plan = PictureSamples.plan
        let apps = FakeOtherApps()
        var session: ManagerImportSession?
        func sheet(_ importer: any HyperDMImporting, scan: OtherAppScan = OtherAppScan()) -> ManagerImportSheet {
            apps[\.scan] = scan
            apps[\.summary] = OtherAppSamples.summary
            model.support.importer = importer
            model.support.otherApps = apps
            let new = ManagerImportSession(support: model.support)
            session = new
            return ManagerImportSheet(model: model, session: new)
        }
        let none = FakeImporter()
        none[\.available] = false
        try await Camera.take("import-hyperDM", width: 560) { sheet(PictureImporter(plan)) }
        try await Camera.take("import-apps", width: 560) { sheet(none, scan: OtherAppSamples.scan) }
        try await Camera.take("import-both", width: 560) { sheet(PictureImporter(plan), scan: OtherAppSamples.scan) }
        try await Camera.take("import-notFound", width: 560) { sheet(none) }
        try await Camera.take("import-finished", width: 560, then: { await session?.startImport() }) { sheet(none, scan: OtherAppSamples.scan) }
        try await Camera.take("import-bothFinished", width: 560, then: { await session?.startImport() }) {
            sheet(PictureImporter(plan, events: [.finished(PictureSamples.report(plan))]), scan: OtherAppScan(apps: [.init(app: .deluge, counts: [.finishedTorrent: 1])]))
        }
        // The two that stop in the middle.
        var work: Task<Void, Never>?
        func commit() { work = Task { [session] in _ = await session?.startImport() } }
        try await Camera.take("import-committing", width: 560, then: { commit() }) {
            sheet(PictureImporter(plan, events: [.copying(plan.jobs[0].id, fraction: 0.4)], ends: false))
        }
        work?.cancel()
        try await Camera.take("import-adding", width: 560, then: {
            apps[\.progress] = [.adding(name: PictureSamples.torrentName, fraction: 0.42)]
            apps[\.hangs] = true
            commit()
        }) {
            (apps[\.progress], apps[\.hangs]) = ([], false)
            return sheet(none, scan: OtherAppSamples.scan)
        }
        work?.cancel()
        try await Camera.take("import-report", width: 560) { ImportReportSheet(report: PictureSamples.report(plan)) }
    }

    // MARK: Welcome, importing from browsers, and the browser extension

    @Test func welcome() async throws {
        let stage = PictureStage()
        let model = stage.model
        let plan = PictureSamples.plan
        let importer = PictureImporter(plan, events: [.finished(PictureSamples.report(plan))])
        let browsers = FakeBrowserImporter()
        browsers[\.scan] = BrowserSamples.scan
        browsers[\.summary] = BrowserSamples.summary
        let extensions = FakeExtensions([BrowserSamples.personal, BrowserSamples.work])
        extensions.set(BrowserSamples.personal, .loaded)
        let control = FakeCapture()
        let otherApps = FakeOtherApps()
        otherApps[\.summary] = OtherAppSamples.summary
        func open(_ step: WelcomeModel.Step, hyperDM: Bool = true, apps: Bool = false) -> WelcomeModel {
            otherApps[\.scan] = apps ? OtherAppSamples.scan : OtherAppScan()
            model.support.otherApps = otherApps
            model.support.importer = hyperDM ? importer : FakeImporter()
            if !hyperDM { (model.support.importer as? FakeImporter)?[\.available] = false }
            model.support.browserImporter = browsers
            model.support.extensions = extensions
            model.support.installedBrowsers = { [.chrome, .arc] }
            let welcome = WelcomeModel(app: model, control: control)
            while welcome.step != step { welcome.next() }
            return welcome
        }
        let size = PictureCamera.Height.fixed(600)
        try await Camera.take("welcome-1", width: 620, height: size) { WelcomeView(model: model, welcome: open(.welcome)) }
        try await Camera.take("welcome-2-import", width: 620, height: size) { WelcomeView(model: model, welcome: open(.importing)) }
        try await Camera.take("welcome-2-browsersOnly", width: 620, height: size) { WelcomeView(model: model, welcome: open(.importing, hyperDM: false)) }
        try await Camera.take("welcome-2-apps", width: 620, height: size) { WelcomeView(model: model, welcome: open(.importing, apps: true)) }
        var shown: WelcomeModel?
        try await Camera.take("welcome-2-finished", width: 620, height: size, then: { await shown?.startImport() }) {
            shown = open(.importing)
            return WelcomeView(model: model, welcome: shown!)
        }
        try await Camera.take("welcome-3-extension", width: 620, height: size) { WelcomeView(model: model, welcome: open(.browserExtension)) }
        await control.see("Chrome", at: .now)
        try await Camera.take("welcome-4-done", width: 620, height: size, then: { await shown?.startImport() }) {
            let welcome = open(.importing)
            shown = welcome
            return WelcomeView(model: model, welcome: welcome)
                .task { await welcome.prepareImport(); await welcome.startImport(); await welcome.setup.refresh(); welcome.next(); welcome.next() }
        }
        browsers[\.scan] = BrowserScan(profiles: [])
        try await Camera.take("welcome-2-nothing", width: 620, height: size) { WelcomeView(model: model, welcome: open(.importing, hyperDM: false)) }
    }

    @Test func browserImportAndExtension() async throws {
        let model = PictureStage().model
        let browsers = FakeBrowserImporter()
        browsers[\.scan] = BrowserSamples.scan
        browsers[\.summary] = BrowserSamples.summary
        try await Camera.take("browserImport-found", width: 560) { BrowserImportSheet(model: model, session: BrowserImportSession(importer: browsers)) }
        var session: BrowserImportSession?
        try await Camera.take("browserImport-finished", width: 560, then: { await session?.startImport() }) {
            session = BrowserImportSession(importer: browsers)
            return BrowserImportSheet(model: model, session: session!)
        }
        var work: Task<Void, Never>?
        try await Camera.take("browserImport-copying", width: 560, then: {
            browsers[\.progress] = [.continuing(name: "Ubuntu Studio 26.04 Desktop.iso", fraction: 0.42)]
            browsers[\.hangs] = true
            work = Task { [session] in await session?.startImport() }
        }) {
            (browsers[\.progress], browsers[\.hangs]) = ([], false)
            session = BrowserImportSession(importer: browsers)
            return BrowserImportSheet(model: model, session: session!)
        }
        work?.cancel()

        let extensions = FakeExtensions([BrowserSamples.personal])
        extensions.set(BrowserSamples.personal, .loaded)
        model.support.extensions = extensions
        let control = FakeCapture()
        await control.see("Chrome", at: .now)
        var setup: ExtensionSetupModel?
        func window(_ browsers: [ChromiumBrowser], _ control: any CaptureControlling) -> ExtensionSetupWindow {
            model.support.installedBrowsers = { browsers }
            setup = ExtensionSetupModel(app: model, control: control)
            return ExtensionSetupWindow(setup: setup!)
        }
        try await Camera.take("extension-connected", width: 580, height: .fixed(620), then: {
            await setup?.openExtensionsPage()
            setup?.showFolder()
        }) { window([.chrome], control) }
        try await Camera.take("extension-safari", width: 580, height: .fixed(620)) { window([], FakeCapture()) }
        try await Camera.take("extension-captureOff", width: 580, height: .fixed(620)) { window([.chrome], UnavailableCapture()) }
    }

    // MARK: Search and feeds, on this Mac only

    @Test func searchAndFeeds() async throws {
        let hash = PictureSamples.hash
        let server = try await ScriptedSource.start { request in
            if request.path.hasSuffix("feed.xml") {
                let items = ["Tides", "Lighthouses", "The Old Harbour", "Sailing by Night"].enumerated().map { index, title in
                    "<item><title>Episode \(12 - index): \(title)</title><guid>\(index)</guid>"
                        + "<pubDate>Mon, \(["21 Dec", "14 Dec", "7 Dec", "30 Nov"][index]) 2026 08:00:00 GMT</pubDate>"
                        + "<enclosure url=\"\(request.path)/\(index).mp3\" length=\"\(48_000_000 + index * 3_000_000)\" type=\"audio/mpeg\"/></item>"
                }
                return .text("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Harbour Radio</title>\(items.joined())</channel></rss>")
            }
            let items = ["Public Domain Film Archive 2026", "Open Course Library", "Field Recordings, Volume Two"].enumerated().map { index, title in
                "<item><title>\(title)</title><size>\(5_368_709_120 / (index + 1))</size><pubDate>Mon, \(20 - index) Dec 2026 08:00:00 GMT</pubDate>"
                    + "<torznab:attr name=\"magneturl\" value=\"magnet:?xt=urn:btih:\(hash.dropLast())\(index)\"/>"
                    + "<torznab:attr name=\"seeders\" value=\"\(140 - index * 55)\"/><torznab:attr name=\"peers\" value=\"\(160 - index * 50)\"/></item>"
            }
            return .text("<?xml version=\"1.0\"?><rss version=\"2.0\" xmlns:torznab=\"http://torznab.com/schemas/2015/feed\"><channel>\(items.joined())</channel></rss>")
        }
        let app = try LiveApp()
        await app.launch()
        _ = try await app.startServices()
        let model = try #require(app.model)
        let search = try #require(model.search), sources = try #require(model.searchSettings), feeds = try #require(model.feeds)
        try await Camera.take("search-noSources", width: 800, height: .fixed(560)) { SearchView(model: search) }
        try await Camera.take("settings-searchEmpty", width: 760, height: .whole(startingAt: 500)) { SearchSettingsView(model: sources) }
        for (name, path) in [("Library Index", "library"), ("Archive Index", "archive")] {
            sources.presentAdd()
            let form = try #require(sources.editor)
            (form.name, form.address) = (name, server.baseURL.appending(path: path).absoluteString)
            await sources.save(form)
        }
        await search.reloadSources()
        try await Camera.take("search-start", width: 800, height: .fixed(560)) { SearchView(model: search) }
        search.query = "archive"
        await search.search()?.value
        try await Camera.take("search-results", width: 800, height: .fixed(560)) { SearchView(model: search) }
        try await Camera.take("settings-search", width: 760, height: .whole(startingAt: 500)) { SearchSettingsView(model: sources) }

        try await Camera.take("feedEditor-new", width: 540) { FeedEditorSheet(model: feeds, form: FeedForm(adding: nil)) }
        feeds.presentAdd(server.baseURL.appending(path: "feed.xml"))
        let form = try #require(feeds.editor)
        form.autoDownload = false
        await feeds.save(form)
        let feed = try #require(feeds.feeds.first)
        await app.wait(30) { feeds.items[feed.id]?.count == 4 }
        try await Camera.take("feed-items", width: 800, height: .fixed(560)) { FeedDetailView(model: feeds, feedID: feed.id) }
        try await Camera.take("feedEditor-edit", width: 540) { FeedEditorSheet(model: feeds, form: FeedForm(editing: feed)) }
        PictureSamples.fill(model)
        model.sidebar = .feed(feed.id)
        try await Camera.take("main-feed", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: model))) { window(model) }
        model.sidebar = .search
        try await Camera.take("main-search", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: model))) { window(model) }
        model.sidebar = .all
        try await Camera.take("sidebar-feeds", width: 200, height: .fixed(620)) { Sidebar(model: model) }

        try await Camera.takeSheet("alert-removeFeed", then: { feeds.removal = feed }) { window(model) }
        feeds.removal = nil
        try await Camera.takeSheet("alert-removeSource", then: { sources.removal = sources.sources.first }) { SearchSettingsView(model: sources) }
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    // MARK: Menu bar and Help

    @Test func menuBarAndHelp() async throws {
        let idle = PictureStage()
        try await Camera.take("menubar-idle", width: 320) { MenuBarContent(model: idle.model) }
        let full = PictureStage.full()
        try await Camera.take("menubar-busy", width: 320) { MenuBarContent(model: full.model) }
        await full.model.desktop?.watcher.poll()
        full.pasteboard.copy("https://files.example.com/pub/Workshop-Image-14.2.iso")
        await full.model.desktop?.watcher.poll()
        #expect(full.model.desktop?.offer != nil)
        try await Camera.take("menubar-offer", width: 320) { MenuBarContent(model: full.model) }
        try await Camera.take("main-offer", width: 1_000, height: .fixed(620), sidebar: AnyView(Sidebar(model: full.model))) { window(full.model) }
        try await Camera.take("help-whole", width: 520, height: .whole(startingAt: 560)) { HelpView() }
    }

    // MARK: Questions

    @Test func questions() async throws {
        try await Camera.take("alert-quit") { AppDelegate.quitAlert(active: 3, nonResumable: 1) }
        try await Camera.take("alert-quitOne") { AppDelegate.quitAlert(active: 1, nonResumable: 0) }
        try await Camera.take("alert-notSaved") {
            AppDelegate.saveAlert("The disk is full. Free some space, then try again. If you quit now, the latest changes to your downloads are lost.")
        }
        try await Camera.take("alert-sleep") { AfterAllAlert.alert(.sleep) }
        try await Camera.take("alert-shutDown") { AfterAllAlert.alert(.shutDown) }
        try await Camera.take("alert-password") { PasswordAlert.alert(archiveName: "Photo Set.rar", previousWasWrong: false).0 }
        try await Camera.take("alert-passwordWrong") { PasswordAlert.alert(archiveName: "Photo Set.rar", previousWasWrong: true).0 }
        try await Camera.take("alert-duplicate") { DuplicateAlert.alert(name: "Annual Report.pdf", folder: "Downloads") }

        let stage = PictureStage.full()
        let model = stage.model
        let paused = stage.job("Map Tiles North.zip"), done = stage.job("Annual Report.pdf")
        try await Camera.takeSheet("alert-remove", then: { model.removal = Removal(ids: [paused.id], affected: [paused]) }) { window(model) }
        model.removal = nil
        try await Camera.takeSheet("alert-trash", then: { model.fileRemoval = Removal(ids: [done.id], affected: [done]) }) { window(model) }
        model.fileRemoval = nil
        try await Camera.takeSheet("alert-message", then: {
            model.alert = AppAlert(title: "The action after all downloads failed",
                                   detail: "Your downloads are finished. Put your Mac to sleep or shut it down from the Apple menu.")
        }) { window(model) }
        model.alert = nil
    }
}
