import AppKit
import Foundation
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import MacDMTorrent
import SwiftUI
import Testing
@testable import MacDM

private extension Job {
    func failing(_ error: EngineError?) -> Job {
        var job = self
        job.lastError = error?.jobError()
        return job
    }
}

/// Per-torrent options, menus, rows, and the torrent settings, on sample data.
@MainActor
struct TorrentControlTests {
    private func torrent(_ status: JobStatus = .completed, name: String = "Album", seeding: SeedingState = .active(since: .distantPast),
                         options: TorrentOptions = TorrentOptions(), error: EngineError? = nil) -> Job {
        var state = TorrentState(infoHash: String(repeating: "ab", count: 20), pieceLength: 100, pieceCount: 10,
                                 files: [TorrentFile(path: ["d", "a"], length: 400), TorrentFile(path: ["b"], length: 600)])
        state.seeding = seeding
        state.options = options
        return Job(kind: .torrent, name: name, sources: [Source(url: URL(filePath: "/nonexistent/x.torrent"))],
                   destinationDirectory: "/nonexistent", finalPath: status == .completed ? "/nonexistent/\(name)" : nil,
                   totalBytes: 1_000, status: status, torrent: state).failing(error)
    }

    private func enabled(_ job: Job) -> Set<JobAction> { Set(JobAction.allCases.filter { $0.isEnabled(for: [ActionItem(job)]) }) }

    @Test func torrentCommandsAreOfferedWhenTheyMakeSense() {
        let mine: Set<JobAction> = [.forceStart, .torrentOptions, .uploadLimit, .superSeeding, .setLocation, .rename, .locate, .stopFileWork]
        #expect(enabled(torrent()).intersection(mine) == mine.subtracting([.locate]))
        #expect(!enabled(torrent(.running)).contains(.superSeeding))
        #expect(!enabled(torrent(seeding: .stopped(.byOwner))).contains(.superSeeding))
        let missing = enabled(torrent(seeding: .stopped(.filesMissing)))
        #expect(missing.isSuperset(of: [.locate, .downloadAgain]) && missing.isDisjoint(with: [.setLocation, .rename]))
        #expect(enabled(torrent(seeding: .stopped(.damaged))).isSuperset(of: [.locate, .downloadAgain]))
        #expect(enabled(torrent(.failed, error: .filesMissing)).contains(.locate))
        // Any download can be renamed and moved; the rest is for torrents.
        #expect(enabled(Fixture().job("a.zip")).intersection(mine) == [.setLocation, .rename])
        #expect(!JobAction.rename.isEnabled(for: [ActionItem(torrent()), ActionItem(torrent())]))
    }

    /// Two changes made one after the other both count, although the second one was made before the
    /// first came back from the queue.
    @Test func optionsAreChangedOnTheNewestOnes() async throws {
        let model = Fixture().model
        let queue = model.queue
        let made = torrent()
        await queue.insert([made])
        let job = made.id
        model.changeOptions([job]) { $0.inOrder = true }
        model.changeOptions([job]) { $0.uploadLimit = 5_000 }
        model.changeOptions([job]) { $0.maximumPeers = 12 }
        await model.optionChanges?.value
        let options = try #require(await queue.allJobs().first { $0.id == job }?.torrent?.options)
        #expect(options.inOrder && options.uploadLimit == 5_000 && options.maximumPeers == 12)
    }

    @Test func aRowSaysWhatIsDoneToTheFiles() {
        func row(_ job: Job, _ phase: TorrentProgress.Phase, queued: Bool = false) -> JobRow {
            JobRow(job: job, activity: JobActivity(torrent: TorrentActivity(phase: phase, isQueuedForSeeding: queued, availability: 2.5)))
        }
        let moving = row(torrent(), .moving(0.254))
        #expect(moving.statusNote == "Moving files… \(Format.percent(0.254))" && moving.isWorkingOnFiles)
        #expect(row(torrent(), .moving(0.354)).fileWorkText == "Moving \(Format.percent(0.354))" && row(torrent(), .seeding).fileWorkText == nil)
        #expect(row(torrent(.paused), .moving(0.5)).statusNote?.hasPrefix("Moving files…") == true)
        #expect(row(torrent(), .checking(.nan)).fileWork?.fraction.isFinite == true)
        #expect(row(torrent(), .seeding, queued: true).statusNote == "Queued for seeding")
        #expect(row(torrent(), .seeding).availability == 2.5 && !row(torrent(), .seeding).isWorkingOnFiles)
        for job in [torrent(seeding: .stopped(.filesMissing)), torrent(.failed, error: .filesMissing)] {
            #expect(JobRow(job: job).statusNote == TorrentFilesProblem.missing.message)
        }
        #expect(JobRow(job: torrent(seeding: .stopped(.damaged))).statusNote == TorrentFilesProblem.damaged.message)
        #expect(torrent(seeding: .stopped(.policyMet)).torrentFilesProblem == nil)
    }

    @Test func theNewColumnsSort() {
        let low = JobRow(job: torrent(options: TorrentOptions(uploadLimit: 10)), activity: JobActivity(torrent: TorrentActivity(phase: .seeding, availability: 1)))
        let high = JobRow(job: torrent(options: TorrentOptions(uploadLimit: 20)), activity: JobActivity(torrent: TorrentActivity(phase: .seeding, availability: 3)))
        let none = JobRow(job: torrent())
        for column in [SortColumn.availability, .uploadLimit] {
            #expect(TableSort.compare(low, high, by: column) == .orderedAscending)
            #expect(!TableColumnID.isDefaultVisible(column) && !TableColumnID.title(column).isEmpty)
        }
        // No limit is more than any limit.
        #expect(TableSort.compare(high, none, by: .uploadLimit) == .orderedAscending)
        #expect(TableSort.compare(none, low, by: .availability) == .orderedAscending)
    }

    @Test func numbersInSettingsAreTyped() throws {
        let limit = CountStyle(zero: "Unlimited")
        #expect(limit.format(0) == "Unlimited" && limit.format(1_500) == "1500")
        #expect(try limit.parse("unlimited") == 0 && limit.parse(" ") == 0 && limit.parse("12") == 12)
        #expect(throws: (any Error).self) { try limit.parse("many") }
        #expect(throws: (any Error).self) { try CountStyle().parse("") }
        #expect(SpeedLimitField.shown(nil).text.isEmpty && SpeedLimitField.shown(0).text.isEmpty)
        let shown = SpeedLimitField.shown(2 * SpeedUnit.megabytes.rawValue)
        #expect(shown.text == "2" && shown.unit == .megabytes)
    }

    @Test func theBlocklistLineSaysWhatIsBlockedNow() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func text(_ status: BlocklistStatus, on: Bool = true) -> String {
            TorrentSettingsModel.describe(status, isEnabled: on, now: now).joined(separator: "\n")
        }
        #expect(text(BlocklistStatus()).contains("nobody is blocked"))
        let good = text(BlocklistStatus(rangeCount: 12, ignoredLines: 3, updatedAt: now - 7_200))
        #expect(good.hasPrefix("12 address ranges, ignored lines: 3, from"))
        #expect(text(BlocklistStatus(rangeCount: 12), on: false).contains("is off"))
        // The old list stays in use.
        let offline = text(BlocklistStatus(rangeCount: 12, lastError: .notReachable))
        #expect(offline.contains(BlocklistError.notReachable.message) && !offline.contains("may not be blocked"))
        #expect(text(BlocklistStatus(rangeCount: 12, lastError: .damaged)).contains("may not be blocked"))
        let closed = text(BlocklistStatus(rangeCount: 12, lastError: .damaged, refusesEverybody: true))
        #expect(closed.contains("connect to nobody") && !closed.contains("may not be blocked"))
        #expect(!text(BlocklistStatus(rangeCount: 12, refusesEverybody: true), on: false).contains("connect to nobody"))
    }

    @Test func aBlocklistAddressIsCheckedBeforeItIsSaved() {
        let fixture = Fixture()
        let settings = TorrentSettingsModel(app: fixture.model)
        #expect(Settings().torrentBlocklistURL.isEmpty)
        for bad in ["nonsense", "ftp://a.example.com/x", "file:///etc/hosts", "https://"] {
            #expect(settings.setBlocklistAddress(bad) == BlocklistError.invalidAddress.message)
        }
        #expect(fixture.model.settings.torrentBlocklistURL.isEmpty)
        #expect(settings.setBlocklistAddress(" https://lists.example.com/a.gz ") == nil)
        #expect(fixture.model.settings.torrentBlocklistURL == "https://lists.example.com/a.gz")
        #expect(settings.setBlocklistAddress("") == nil && fixture.model.settings.torrentBlocklistURL.isEmpty)
    }

    @Test func watchFolderProblemsAreListedOnceForEachFile() {
        let model = Fixture().model
        let error = EngineError.invalidTorrent("x").jobError()
        for name in ["a.torrent", "b.torrent", "a.torrent", nil] { model.watchFolderFailed(WatchFolderProblem(fileName: name, error: error)) }
        #expect(model.watchFolderProblems.map(\.fileName) == [nil, "a.torrent", "b.torrent"])
        for number in 0..<50 { model.watchFolderFailed(WatchFolderProblem(fileName: "\(number)", error: error)) }
        #expect(model.watchFolderProblems.count == WatchFolderNotice.limit)
    }

    @Test func aTorrentThatWasNotAddedIsNotified() async {
        let problem = WatchFolderProblem(fileName: "a.torrent", error: EngineError.invalidTorrent("x").jobError())
        let fixture = DesktopFixture()
        fixture.model.watchFolderFailed(problem)
        let posted = await fixture.posted()
        #expect(posted.map(\.title) == ["Torrent Not Added"] && posted.first?.body.hasPrefix("a.torrent\n") == true)
        let quiet = DesktopFixture { $0.notifyOnFailure = false }
        quiet.model.watchFolderFailed(problem)
        #expect(await quiet.posted().isEmpty && quiet.model.watchFolderProblems.count == 1)
    }

    @Test func droppedThingsBecomeTheSource() {
        let form = CreateTorrentForm(queue: Fixture().model.queue)
        #expect(form.recipe == nil && !form.canCreate && !form.includesHiddenFiles && form.startSeeding)
        #expect(!form.take([URL(string: "https://a.example.com/")!]) && !form.take([]))
        #expect(form.take([URL(filePath: "/nonexistent/Album")]))
        form.trackers = "http://a.example.com/x\n\nhttp://b.example.com/y\n"
        form.webSeeds = " http://c.example.com/ \n\n"
        #expect(form.recipe?.trackers == [["http://a.example.com/x"], ["http://b.example.com/y"]])
        #expect(form.recipe?.webSeeds == ["http://c.example.com/"] && form.recipe?.version == .hybrid)
        #expect(Set([TorrentMetaVersion.v1, .v2, .hybrid].map(CreateTorrentForm.note)).count == 3)
        #expect(Format.pieceLength(16_384) == "16 KiB" && Format.pieceLength(4_194_304) == "4 MiB")
        #expect(Format.pieceLength(262_144) == "256 KiB" && Format.pieceLength(1_048_575) == "1 MiB")
    }

    /// An option that is still on its way does not put the old value of Force Start back.
    @Test func forceStartWaitsForItsTurn() async throws {
        let model = Fixture().model
        let job = torrent()
        await model.queue.insert([job])
        model.changeOptions([job.id]) { $0.inOrder = true }
        let before = model.optionChanges
        model.forceStart([job.id], true)
        #expect(model.optionChanges != before)
        await model.optionChanges?.value
        #expect(await model.queue.allJobs().first?.torrent?.options.inOrder == true)
    }

    /// Every new view is built and drawn once, without a window.
    @Test func theNewViewsLayOut() {
        let fixture = Fixture()
        let jobs = [torrent(), torrent(seeding: .stopped(.filesMissing)), torrent(.failed, error: .filesMissing)]
        fixture.show(jobs)
        for job in jobs {
            fixture.model.selection = [job.id]
            draw(InspectorContent(inspector: InspectorModel(app: fixture.model), tab: .constant(.options)))
        }
        let form = CreateTorrentForm(queue: fixture.model.queue)
        draw(CreateTorrentSheet(model: fixture.model, form: form))
        fixture.model.watchFolderFailed(WatchFolderProblem(fileName: "a.torrent", error: EngineError.invalidTorrent("x").jobError()))
        fixture.model.updateSettings {
            $0.torrentWatchFolder = "/nonexistent"
            $0.torrentUseProxy = true
        }
        draw(TorrentSettingsView(model: fixture.model), height: 2_400)
        draw(DownloadsSettingsView(model: fixture.model))
        draw(AdvancedSettingsView(model: fixture.model))
        draw(HelpView(), height: 1_600)
        for kind in [Prompt.Kind.uploadLimit, .rename] {
            draw(PromptSheet(model: fixture.model, prompt: Prompt(kind: kind, ids: [jobs[0].id])))
        }
    }
}

/// The same with torrents that run in this process, on the loopback policy.
@MainActor
@Suite(.serialized)
struct TorrentControlLiveTests {
    /// Makes a torrent from two files, and seeds it.
    private func made(_ app: LiveApp) async throws -> (id: Job.ID, folder: URL, output: URL) {
        let folder = app.temporary.url.appending(path: "Made", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 90_000).write(to: folder.appending(path: "one.bin"))
        try Data(repeating: 9, count: 50_000).write(to: folder.appending(path: "two.bin"))
        try Data("x".utf8).write(to: folder.appending(path: ".hidden"))
        let form = CreateTorrentForm(queue: app.model.queue)
        #expect(form.take([folder]))
        await form.summarize()
        #expect(form.summary?.fileCount == 2 && form.summary?.totalBytes == 140_000 && form.problem == nil)
        #expect(form.fileName == "Made.torrent")
        form.includesHiddenFiles = true
        await form.summarize()
        #expect(form.summary?.fileCount == 3)
        form.includesHiddenFiles = false
        await form.summarize()
        let output = app.temporary.url.appending(path: "Made.torrent")
        form.create(output)
        #expect(form.isCreating)
        await form.finish()
        #expect(form.state == .done(output, seeds: true) && form.problem == nil)
        await app.wait { app.model.boxes.count == 1 }
        let id = try app.only()
        // The row says so as soon as it begins; the client itself takes a moment longer.
        let deadline = ContinuousClock.now + .seconds(30)
        while await app.model.queue.torrentSnapshot(id)?.phase != .seeding, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return (id, folder, output)
    }

    @Test func aTorrentIsMadeSeededAndChanged() async throws {
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .forever }
        let (id, folder, output) = try await made(app)
        #expect(FileManager.default.fileExists(atPath: output.path(percentEncoded: false)))
        let model = app.model!

        // Options, from the menu.
        model.perform(.superSeeding, on: [id])
        await app.wait { app.job(id)?.torrent?.options.superSeeding == true }
        model.perform(.superSeeding, on: [id])
        await app.wait { app.job(id)?.torrent?.options.superSeeding == false }
        model.perform(.forceStart, on: [id])
        await app.wait { app.job(id)?.torrent?.options.isForced == true }
        model.perform(.forceStart, on: [id])
        await app.wait { app.job(id)?.torrent?.options.isForced == false }

        // A file, inline in the inspector.
        model.selection = [id]
        let inspector = InspectorModel(app: model)
        await inspector.refresh()
        let row = try #require(inspector.files.roots.first { $0.name == "one.bin" })
        inspector.beginRenaming([row.id])
        #expect(inspector.renamedFile == row.id && inspector.newFileName == "one.bin")
        inspector.newFileName = "first.bin"
        await inspector.commitFileName()
        #expect(model.alert == nil && inspector.renamedFile == nil)
        #expect(app.files(in: folder) == ["first.bin", "two.bin"])
        // A name that is taken changes nothing, and is said.
        await app.wait { app.job(id)?.torrent?.files.contains { $0.path == ["first.bin"] } == true }
        await inspector.refresh()
        inspector.beginRenaming([try #require(inspector.files.roots.first { $0.name == "first.bin" }).id])
        inspector.newFileName = "two.bin"
        await inspector.commitFileName()
        #expect(model.alert != nil && app.files(in: folder) == ["first.bin", "two.bin"])
        model.alert = nil

        // The place.
        let place = app.temporary.url.appending(path: "place", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        app.system.choices = [place]
        model.perform(.setLocation, on: [id])
        await app.wait { app.job(id)?.destinationDirectory == place.plainPath }
        #expect(app.files(in: place.appending(path: "Made")) == ["first.bin", "two.bin"])
        #expect(app.system.asked.last?.kind == .folder && model.alert == nil)
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func missingFilesAreLocatedAndRemovedWithTheirData() async throws {
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .forever }
        let (id, folder, _) = try await made(app)
        let model = app.model!
        let elsewhere = app.temporary.url.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: folder, to: elsewhere.appending(path: "Made"))
        model.perform(.recheck, on: [id])
        await app.wait { app.job(id)?.torrentFilesProblem == .missing }
        #expect(model.boxes[id]?.row.statusNote == TorrentFilesProblem.missing.message)

        // The check has let go of the files.
        await app.wait { model.boxes[id]?.row.torrent == nil }
        app.system.choices = [elsewhere.appending(path: "Made")]
        model.perform(.locate, on: [id])
        await app.wait { app.job(id)?.torrentFilesProblem == nil && app.job(id)?.folder == elsewhere.plainPath }
        #expect(model.alert == nil)

        await model.confirmRemoveAndDelete(Removal(ids: [id], affected: [try #require(app.job(id))]))
        await app.wait { app.model.boxes.isEmpty }
        // What is not the torrent's stays: a hidden file, and so its folder.
        #expect(app.files(in: elsewhere.appending(path: "Made")).isEmpty && model.alert == nil)
        #expect(FileManager.default.fileExists(atPath: elsewhere.appending(path: "Made/.hidden").path(percentEncoded: false)))
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func aBlocklistIsImportedAndCounted() async throws {
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentBlocklistEnabled = true }
        let settings = TorrentSettingsModel(app: app.model)
        let file = app.temporary.url.appending(path: "list.p2p")
        try Data("one:203.0.113.0-203.0.113.9\ntwo:198.51.100.1-198.51.100.2\nnonsense\n".utf8).write(to: file)
        app.system.choices = [file]
        await settings.importBlocklist()
        for _ in 0..<1_000 where settings.blocklist.isBusy {
            try await Task.sleep(for: .milliseconds(10))
            await settings.refresh()
        }
        #expect(settings.blocklist.rangeCount == 2 && settings.blocklist.ignoredLines == 1 && settings.importProblem == nil)
        #expect(settings.blocklistLines.first?.hasPrefix("2 address ranges, ignored lines: 1") == true)

        // No address is set: nothing is asked for.
        await settings.updateBlocklist()
        #expect(settings.importProblem == BlocklistError.invalidAddress.message && settings.blocklist.rangeCount == 2)
        let empty = app.temporary.url.appending(path: "empty.p2p")
        try Data("nothing\n".utf8).write(to: empty)
        app.system.choices = [empty]
        await settings.importBlocklist()
        #expect(settings.importProblem != nil && settings.blocklist.rangeCount == 2)
        await settings.removeBlocklist()
        #expect(settings.blocklist.rangeCount == 0)

        #expect(settings.statisticsLines.count == 6 && settings.banned.isEmpty)
        await settings.resetStatistics()
        #expect(settings.statistics?.allTime.added == 0)
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func theWatchFolderSaysWhatItCouldNotAdd() async throws {
        let app = try LiveApp()
        await app.launchForTorrents()
        let folder = app.temporary.url.appending(path: "watched", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a torrent".utf8).write(to: folder.appending(path: "bad.torrent"))
        let settings = TorrentSettingsModel(app: app.model)
        app.system.choices = [folder]
        await settings.chooseWatchFolder()
        #expect(app.model.settings.torrentWatchFolder == folder.plainPath)
        await app.wait { app.model.watchFolderProblems.first?.fileName == "bad.torrent" }
        settings.turnOffWatchFolder()
        #expect(app.model.watchFolderProblems.isEmpty && app.model.settings.torrentWatchFolder.isEmpty)
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func aTorrentGoesToTheTopWithoutACheck() async throws {
        let app = try LiveApp()
        await app.launchForTorrents { $0.maxRunningJobs = 1 }
        var first: [Job.ID] = []
        for (name, seed) in [("a.bin", 1), ("b.bin", 2)] {
            let fixture = TorrentFixture.single(name, size: 40_000, seed: seed)
            first.append(try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual, startPaused: true)))
        }
        let form = app.form(AddRequest(urls: [try app.torrentFile(.single("c.bin", size: 40_000, seed: 3))], origin: .manual))
        await form.runTorrent(app.model.queue, existing: app.model.torrentJob)
        form.startImmediately = false
        form.addToTop = true
        form.torrent.skipsCheck = true
        let draft = try #require(form.drafts().first)
        #expect(draft.torrent?.options.skipsCheck == true)
        #expect(await form.submit([draft], to: app.model.queue))
        form.torrent.close(app.model.queue)
        await app.wait { app.model.boxes.count == 3 }
        let order = await app.model.queue.allJobs().sorted(by: TableSort.startsBefore).map(\.id)
        #expect(order.count == 3 && Array(order.dropFirst()) == first)
        await app.quit()
        #expect(app.blocked.isEmpty)
    }
}
