import AppKit
import Foundation
import MacDMFeeds
import MacDMModels
import MacDMQueue
import MacDMStore
import MacDMTestSupport
import Testing
@testable import MacDM

/// Everything of milestone 2 on the real stack: a loopback browser, feeds, and schedules.
@MainActor
@Suite(.serialized)
struct MilestoneTests {
    private func seeded(_ size: Int64, _ seed: Int) -> String { RangeContent(seed: seed, size: size).sha256 }

    // MARK: Capture

    @Test func C1_aCaptureBecomesACompletedFile() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        #expect(browser.port != 47_611)

        let answer = try await browser.capture(server.url("photos.zip", size: 3_000_000, seed: 4, ["cookie": "session:abc"]),
                                               ["filename": "holiday.zip", "cookies": "session=abc"])
        #expect(answer.status == 201)
        let id = try #require(answer.ids("ids").first)
        await app.waitFor(.completed, id)
        let job = try #require(app.job(id))
        #expect(job.name == "holiday.zip" && job.origin == .browser(name: "Chrome"))
        #expect(try sha256(try #require(job.finalPath)) == seeded(3_000_000, 4))

        let status = try await browser.send("GET", "status")
        #expect(status.status == 200 && status.body["running"] as? Int == 0)
        await app.quit()
        // The port is closed again.
        await #expect(throws: (any Error).self) { try await browser.send("GET", "ping") }
        #expect(app.blocked.isEmpty)
    }

    @Test func aPairedBrowserIsSeenBeforeItsFirstCapture() async throws {
        let app = try LiveApp()
        await app.launch()
        var browser = try await app.startServices()
        browser.name = "Brave"
        let control = try #require(app.model.live?.control)
        #expect(await control.status().lastSeen.isEmpty)

        let stranger = TestBrowser(port: browser.port, token: "wrong", name: "Edge")
        #expect(try await stranger.send("GET", "status").status == 401)
        #expect(await control.status().lastSeen.isEmpty)

        #expect(try await browser.send("GET", "status").status == 200)
        #expect(await Array(control.status().lastSeen.keys) == ["Brave"])
        await app.quit()
    }

    /// The existing job is named, so the browser gives up its copy; a paused one goes on.
    @Test func aCaptureOfAListedDownloadNamesAndResumesIt() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let url = server.url("again.zip", size: 400_000, seed: 2)
        let id = try await app.add(JobDraft(url: url, origin: .manual, startPaused: true))
        await app.waitFor(.paused, id)

        let answer = try await browser.capture(url)
        #expect(answer.status == 201)
        #expect(answer.ids("duplicates") == [id] && answer.ids("ids").isEmpty && answer.ids("completed").isEmpty)
        await app.waitFor(.completed, id)
        #expect(app.model.boxes.count == 1 && app.model.addRequest == nil)
        await app.quit()
    }

    /// The browser keeps its copy, and the owner is asked.
    @Test func aCaptureOfAFinishedDownloadAsks() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let url = server.url("done.zip", size: 200_000, seed: 3, ["cookie": "session:new"])
        let first = try #require(try await browser.capture(url, ["cookies": "session=new"]).ids("ids").first)
        await app.waitFor(.completed, first)

        let answer = try await browser.capture(url, ["cookies": "session=new"])
        #expect(answer.status == 201)
        #expect(answer.ids("completed") == [first] && answer.ids("duplicates").isEmpty && answer.ids("ids").isEmpty)
        #expect(app.model.boxes.count == 1)

        let request = try #require(app.model.addRequest)
        let form = AddForm(request: request, defaultDirectory: app.model.settings.downloadDirectory)
        #expect(form.wasDownloadedBefore && form.duplicates.map(\.existing) == [first])
        #expect(form.duplicates.allSatisfy(\.completed) && form.sendsBrowserSecrets)
        #expect(await form.downloadAgain(app.model.queue))
        await app.wait { app.model.boxes.count == 2 }
        let second = try #require(app.model.boxes.keys.first { $0 != first })
        await app.waitFor(.completed, second)
        #expect(try sha256(try #require(app.job(second)?.finalPath)) == seeded(200_000, 3))
        #expect(app.job(second)?.finalPath != app.job(first)?.finalPath)
        await app.quit()
    }

    /// `confirm` adds nothing by itself, and the sheet passes on what the browser gave.
    @Test func aCaptureToConfirmOpensTheSheet() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let url = server.url("asked.zip", size: 90_000, seed: 6, ["cookie": "k:v"])
        #expect(try await browser.capture(url, confirm: true, ["cookies": "k=v", "filename": "named.zip"]).status == 201)
        await app.wait { app.model.addRequest != nil }
        #expect(app.model.boxes.isEmpty)
        let form = AddForm(request: try #require(app.model.addRequest), defaultDirectory: app.model.settings.downloadDirectory)
        #expect(form.drafts().first?.name == "named.zip")
        // The cookie belongs to that link, not to one typed in its place.
        form.linkText = "http://127.0.0.1:9/other.zip"
        #expect(form.drafts().first?.secrets.isEmpty == true)
        form.linkText = url.absoluteString
        #expect(await form.submit(form.drafts(), to: app.model.queue))
        await app.wait { app.model.boxes.count == 1 }
        await app.waitFor(.completed, try app.only())
        await app.quit()
    }

    /// spec/07 section 3 rule 9: a browser never replaces a file, whatever the owner's own rule is.
    @Test func aCaptureNeverOverwrites() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        app.model.updateSettings { $0.duplicatePolicy = .overwrite }
        let browser = try await app.startServices()
        let folder = app.paths.defaultDownloadDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appending(path: "same.zip")
        try Data("mine".utf8).write(to: existing)

        let id = try #require(try await browser.capture(server.url("same.zip", size: 50_000, seed: 1)).ids("ids").first)
        await app.waitFor(.completed, id)
        #expect(try Data(contentsOf: existing) == Data("mine".utf8))
        let path = try #require(app.job(id)?.finalPath)
        #expect(path != app.path(existing))
        #expect(try sha256(path) == seeded(50_000, 1))
        await app.quit()
    }

    /// The browser's timer fired: one of the two has the file, never both.
    @Test func aCaptureCanBeTakenBackUntilItHasBegun() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()

        // Nothing received yet: dropped.
        app.model.updateSettings { $0.maxRunningJobs = 1 }
        let blocker = try await app.add(JobDraft(url: server.url("slow.bin", size: 5_000_000, ["throttle": "100000"]), origin: .manual))
        await app.wait { (app.model.boxes[blocker]?.row.received ?? 0) > 0 }
        let early = UUID()
        let queued = try #require(try await browser.capture(server.url("early.zip", size: 10), request: early).ids("ids").first)
        let dropped = try await browser.send("POST", "requests/\(early.uuidString)/withdraw", [:])
        #expect(dropped.status == 200 && dropped.body["kept"] as? Bool == false)
        await app.wait { app.job(queued) == nil }

        // Begun: kept.
        app.model.updateSettings { $0.maxRunningJobs = 2 }
        let late = UUID()
        let running = try #require(try await browser.capture(
            server.url("late.zip", size: 5_000_000, ["throttle": "100000"]), request: late).ids("ids").first)
        await app.wait { (app.model.boxes[running]?.row.received ?? 0) > 0 }
        let kept = try await browser.send("POST", "requests/\(late.uuidString)/withdraw", [:])
        #expect(kept.body["kept"] as? Bool == true)
        #expect(app.job(running) != nil)
        await app.quit()
    }

    @Test func aBrowserPausesAndResumes() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let id = try #require(try await browser.capture(server.url("p.zip", size: 3_000_000, ["throttle": "200000"])).ids("ids").first)
        await app.waitFor(.running, id)
        let active = try await browser.send("GET", "jobs?state=active")
        #expect((active.body["jobs"] as? [[String: Any]])?.first?["name"] as? String == "p.zip")
        #expect(try await browser.send("POST", "jobs/\(id.uuidString)/pause", [:]).status == 200)
        await app.waitFor(.paused, id)
        #expect(try await browser.send("POST", "jobs/\(id.uuidString)/resume", [:]).status == 200)
        await app.waitFor(.running, id)
        #expect(try await browser.send("POST", "jobs/\(UUID().uuidString)/pause", [:]).status == 404)
        await app.quit()
    }

    @Test func theServerFollowsTheSettings() async throws {
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let control = try #require(app.model.live?.control)
        #expect(CaptureBrowserSetupSlot.tokens(from: control) != nil)
        app.model.updateSettings { $0.captureAPIEnabled = false }
        await until { await control.status().port == nil }
        await #expect(throws: (any Error).self) { try await browser.send("GET", "ping") }
        app.model.updateSettings { $0.captureAPIEnabled = true }
        await until { await control.status().port != nil }
        await app.quit()
    }

    private func until(_ condition: () async -> Bool) async {
        for _ in 0..<1_500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met")
    }

    // MARK: Clipboard, URL scheme, Services, App Intents

    @Test func aCopiedLinkIsOfferedAndDownloaded() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let pasteboard = SpyPasteboard(), centre = FakeCentre(), time = ManualDesktopClock()
        app.model.installDesktop(DesktopDependencies(
            pasteboard: pasteboard, notifications: centre, dockTile: FakeDockTile(), loginItem: FakeLoginItem(), clock: time.clock))
        let desktop = try #require(app.model.desktop)
        desktop.activate = {}
        await desktop.watcher.poll()
        pasteboard.copy(server.url("copied.zip", size: 700_000, seed: 8).absoluteString)
        await desktop.watcher.poll()
        #expect(desktop.offer != nil)
        #expect(try server.requests().isEmpty && app.model.boxes.isEmpty)

        await desktop.acceptOffer()
        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        await app.waitFor(.completed, id)
        #expect(app.job(id)?.origin == .clipboard)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == seeded(700_000, 8))
        // The notification comes from the queue's own events.
        await time.settle()
        await desktop.notifications.settle()
        #expect(centre.posted.contains { $0.body.contains("copied.zip") || $0.title.contains("copied.zip") })
        await app.quit()
    }

    @Test func linksServicesAndIntentsReachTheRealQueue() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        _ = try await app.startServices()

        let page = server.url("page.zip", size: 60_000, seed: 11)
        var parts = try #require(URLComponents(string: "macdm://add"))
        parts.queryItems = [URLQueryItem(name: "url", value: page.absoluteString)]
        let link = try #require(parts.url.flatMap(MacDMLink.parse))
        await app.hub.handle(link)
        let form = AddForm(request: try #require(app.model.addRequest), defaultDirectory: app.model.settings.downloadDirectory)
        #expect(!form.mayCheck)
        #expect(try server.requests().isEmpty)
        #expect(await form.submit(form.drafts(), to: app.model.queue))
        app.model.addRequest = nil
        await app.wait { app.model.boxes.count == 1 }
        await app.waitFor(.completed, try app.only())

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("See \(server.url("service.zip", size: 10).absoluteString) for more", forType: .string)
        var error: NSString = ""
        ServiceProvider(hub: app.hub).downloadWithMacDM(board, userData: nil, error: &error)
        await app.wait { app.model.addRequest?.origin == .service }
        app.model.addRequest = nil

        let actions = IntentActions(model: app.model)
        let added = try await actions.add(server.url("intent.zip", size: 80_000, seed: 12))
        #expect(added.name == "intent.zip")
        await app.waitFor(.completed, added.id)
        #expect(try sha256(try #require(app.job(added.id)?.finalPath)) == seeded(80_000, 12))
        #expect(try await actions.add(server.url("intent.zip", size: 80_000, seed: 12)).existing)
        await app.quit()
    }

    // MARK: Schedule

    @Test func theScheduleHoldsAndReleasesARealDownload() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        let clock = ManualClock()
        // Monday, noon.
        let noon = try Date("2027-01-04T12:00:00Z", strategy: .iso8601)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        app.time = StackTime(clock: clock, now: { noon.addingTimeInterval((clock.now.offset) / .seconds(1)) },
                             calendar: { [calendar] in calendar })
        await app.launch()
        let window = ScheduleWindow(start: try #require(TimeOfDay(hour: 23, minute: 0)), end: try #require(TimeOfDay(hour: 7, minute: 0)))
        app.model.updateSettings { $0.scheduleWindows = [window] }
        // The queue sends at most four summaries a second, by its own clock.
        let summaries = Task { while !Task.isCancelled { await clock.advance(by: .milliseconds(250)); try? await Task.sleep(for: .milliseconds(20)) } }
        await app.wait { app.model.summary.nextScheduleChange != nil }

        let size: Int64 = 2_000_000
        let id = try await app.add(JobDraft(url: server.url("night.bin", size: size, seed: 9, ["throttle": "400000"]), origin: .manual))
        await app.waitFor(.waiting, id)
        await app.wait { app.model.boxes[id]?.row.activity.waitReason == .schedule }
        #expect(app.model.boxes[id]?.row.canStartAnyway == true)
        let opens = noon.addingTimeInterval(11 * 3_600)
        await app.wait { app.model.downloadsResumeAt == opens }
        let note = app.model.boxes[id]?.row.statusNote(resumesAt: opens)
        #expect(note?.hasPrefix("Waiting for the schedule, which starts") == true)
        #expect(try server.requests().allSatisfy { !$0.path.contains("night.bin") })

        summaries.cancel()
        await summaries.value
        await clock.advance(by: .seconds(11 * 3_600))
        await app.waitFor(.running, id)
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > 0 }
        await clock.advance(by: .seconds(8 * 3_600))
        await app.waitFor(.waiting, id)
        await app.wait { app.model.boxes[id]?.row.activity.waitReason == .schedule }
        await clock.advance(by: .seconds(16 * 3_600))
        await app.waitFor(.completed, id)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == seeded(size, 9))

        // "Start Anyway", outside the window.
        await clock.advance(by: .seconds(8 * 3_600))
        let other = try await app.add(JobDraft(url: server.url("now.bin", size: 1_000, seed: 10), origin: .manual))
        await app.waitFor(.waiting, other)
        app.model.perform(.startNow, on: [other])
        await app.waitFor(.completed, other)
        await app.quit()
    }

    /// Every reason has its own words, and only the owner's own rules can be overruled.
    @Test func everyReasonToWaitIsExplained() {
        var notes: Set<String> = []
        for reason in [WaitReason.schedule, .network, .disk, .volumeUnavailable, .constrainedNetwork, .expensiveNetwork] {
            let job = Job(name: "a", sources: [], destinationDirectory: "/Volumes/Films/new", status: .waiting)
            let row = JobRow(job: job, activity: JobActivity(waitReason: reason))
            notes.insert(row.statusNote ?? "")
            #expect(row.canStartAnyway == [.schedule, .constrainedNetwork, .expensiveNetwork].contains(reason))
        }
        #expect(notes.count == 6 && !notes.contains(""))
        #expect(notes.contains { $0.contains("“Films”") } && notes.contains { $0.contains("Low Data Mode") })
        #expect(JobRow.volume("/Users/someone/Films") == nil)
    }

    // MARK: Feeds

    @Test func aFeedItemBecomesACompletedDownload() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        _ = try await app.startServices()
        let feeds = try #require(app.model.feeds)
        let episode = server.url("episode.mp3", size: 500_000, seed: 14).absoluteString.replacing("&", with: "&amp;")
        try Data("""
        <?xml version="1.0"?><rss version="2.0"><channel><title>Radio</title><item><title>One</title><guid>1</guid>
        <enclosure url="\(episode)" length="500000" type="audio/mpeg"/></item></channel></rss>
        """.utf8).write(to: server.staticDirectory.appending(path: "feed.xml"))

        feeds.presentAdd(server.staticURL("feed.xml"))
        let form = try #require(feeds.editor)
        form.autoDownload = false
        await feeds.save(form)
        let feed = try #require(feeds.feeds.first)
        #expect(feeds.editor == nil && feed.title == "Radio")
        #expect(app.model.settings.feeds.map(\.id) == [feed.id])
        app.model.sidebar = .feed(feed.id)
        #expect(SidebarItem(rawValue: app.model.sidebar.rawValue) == .feed(feed.id))

        await app.wait { feeds.items[feed.id]?.count == 1 }
        let item = try #require(feeds.items[feed.id]?.first)
        feeds.download([item])
        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        await app.waitFor(.completed, id)
        let final = try #require(app.job(id)?.finalPath)
        #expect(try sha256(final) == seeded(500_000, 14))
        await app.wait { feeds.items[feed.id]?.first.flatMap(feeds.downloadedFile)?.path(percentEncoded: false) == final }

        // A removed feed is not left on screen.
        feeds.remove(feed)
        await app.wait { app.model.sidebar == .all }
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    // MARK: Streaming video, switched off

    @Test func withStreamingOffNothingOffersIt() async throws {
        #expect(!Features.streamingVideo)
        #expect(!SettingsTab.shown.contains(.video) && SettingsTab.shown.count == SettingsTab.allCases.count - 1)

        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let link = server.staticURL("film.m3u8")
        let form = AddForm(request: AddRequest(urls: [link]), defaultDirectory: app.model.settings.downloadDirectory)
        await form.runProbe(app.model.queue, delay: .zero)
        #expect(form.probe == .refused("Streaming video is not available in this version.") && !form.canAdd)
        // One the server reveals.
        form.linkText = server.url("play", size: 100, ["type": "application/vnd.apple.mpegurl"]).absoluteString
        await form.runProbe(app.model.queue, delay: .zero)
        #expect(form.probe == .refused("Streaming video is not available in this version."))

        let typed = try await browser.capture(link, ["kind": "hls"])
        #expect(typed.status == 400 && typed.body["error"] as? String == "streamingUnavailable")
        // Refused, so the browser keeps its own download.
        let plain = try await browser.capture(link)
        #expect(plain.status == 503)
        await #expect(throws: IntentActions.Failure.rejected("Streaming video is not available in this version.")) {
            _ = try await IntentActions(model: app.model).add(link)
        }
        #expect(app.model.boxes.isEmpty)
        await app.quit()
    }

    // MARK: A second copy

    @Test func aSecondCopyHandsOverWhatItWasOpenedWith() throws {
        let temporary = try TemporaryDirectory()
        let paths = temporary.paths
        #expect(InstanceHandoff.take(paths: paths) == nil)
        let urls = [URL(string: "macdm://add?url=https%3A%2F%2Fa.example.com%2Fx.zip")!, URL(filePath: "/nonexistent/x.webloc")]
        try InstanceHandoff.leave(urls, paths: paths)
        #expect(InstanceHandoff.take(paths: paths) == urls)
        #expect(InstanceHandoff.take(paths: paths) == nil)

        // Opened with nothing: still a request to come forward.
        try InstanceHandoff.leave([], paths: paths)
        #expect(InstanceHandoff.take(paths: paths) == [])

        try InstanceHandoff.leave(urls, paths: paths)
        #expect(InstanceHandoff.take(paths: paths, now: .now.addingTimeInterval(3_600)) == nil)
        let folder = InstanceHandoff.folder(paths).path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
        #expect(try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int == 0o700)
    }

    @Test func theLockNamesItsHolder() throws {
        let temporary = try TemporaryDirectory()
        #expect(SingleInstanceLock.holder(paths: temporary.paths) == nil)
        let lock = try #require(try SingleInstanceLock(paths: temporary.paths))
        withExtendedLifetime(lock) { #expect(SingleInstanceLock.holder(paths: temporary.paths) == getpid()) }
    }
}
