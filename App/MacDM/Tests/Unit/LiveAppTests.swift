import AppKit
import Foundation
import MacDMImport
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDM
@testable import MacDMStore

private let mebibyte: Int64 = 1 << 20

/// The whole app below its windows, against a real server on this Mac.
@MainActor
@Suite(.serialized)
struct LiveAppTests {
    // MARK: Downloads

    @Test func addedDownloadCompletesAndIsSorted() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        #expect(app.model.isReady)
        app.model.updateSettings { $0.sortIntoCategoryFolders = true }

        let size = 6 * mebibyte + 123
        let id = try await app.add(JobDraft(url: server.url("films.zip", size: size, seed: 5), origin: .manual))
        await app.waitFor(.completed, id)

        let job = try #require(app.job(id))
        let final = try #require(job.finalPath)
        #expect(final == app.path(app.paths.defaultDownloadDirectory.appending(path: "Archives/films.zip")))
        #expect(try sha256(final) == RangeContent(seed: 5, size: size).sha256)
        #expect(job.receivedBytes == size && job.totalBytes == size && job.lastError == nil)
        #expect(app.partFiles().isEmpty)
        #expect(try app.stack.resume.load(id) == nil)
        #expect(app.actions.finished.map(app.path) == [final])
        await app.quit()
        #expect(try app.savedJobs().map(\.status) == [.completed])
        #expect(app.blocked.isEmpty)
    }

    /// The Add sheet's check goes to the real engine.
    @Test func theAddSheetChecksTheLinkWithTheEngine() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let url = server.url("report.pdf", size: 4_096)
        let form = AddForm(request: AddRequest(urls: [url]), defaultDirectory: app.model.settings.downloadDirectory)
        await form.runProbe(app.model.queue, delay: .zero)
        guard case .result(let result) = form.probe else { Issue.record("no result: \(form.probe)"); return }
        #expect(result.fileName == "report.pdf" && result.total == 4_096 && result.isRanged)
        #expect(await app.model.queue.allJobs().isEmpty)
        await app.quit()
    }

    /// App Transport Security applies to app processes, of which this test's host is one.
    @Test func plainHTTPIsAllowedInTheAppProcess() async throws {
        #expect(ProcessInfo.processInfo.processName == "MacDM")
        let security = try #require(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any])
        #expect(security["NSAllowsArbitraryLoads"] as? Bool == true)

        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let url = server.url("plain.bin", size: 100_000, seed: 2)
        #expect(url.scheme == "http" && url.host() == "127.0.0.1")
        let id = try await app.add(JobDraft(url: url, origin: .manual))
        await app.waitFor(.completed, id)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == RangeContent(seed: 2, size: 100_000).sha256)
        await app.quit()
    }

    @Test func pauseThenResumeContinues() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let size = 16 * mebibyte
        let id = try await app.add(JobDraft(url: server.url("slow.bin", size: size, seed: 7, ["throttle": "1500000"]), origin: .manual))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > 2 * mebibyte }

        // Returns once the engine has saved the progress.
        await app.model.queue.pause([id])
        await app.waitFor(.paused, id)
        let before = try #require(try app.stack.resume.load(id))
        #expect(before.receivedBytes > mebibyte && before.receivedBytes < size)
        await app.wait { app.job(id)?.receivedBytes == before.receivedBytes }
        let requests = try server.requests().count

        app.model.perform(.resume, on: [id])
        await app.waitFor(.completed, id)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == RangeContent(seed: 7, size: size).sha256)
        let later = try server.requests().dropFirst(requests)
        #expect(fetchedBytes(later) >= size - before.receivedBytes)
        expectNothingSavedIsAskedForAgain(later, before)
        await app.quit()
    }

    /// A browser hands over a new link for a file that a half-done download has: nothing is added,
    /// and that download goes on from what it has (spec/07 section 2.2).
    @Test func aNewLinkFromTheBrowserGoesOnWithTheDownloadItBelongsTo() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let size = 16 * mebibyte
        let old = server.url("disc.bin", size: size, seed: 7, ["etag": "v1", "throttle": "1500000"])
        let id = try await app.add(JobDraft(url: old, origin: .manual))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > 2 * mebibyte }
        await app.model.queue.pause([id])
        await app.waitFor(.paused, id)
        let before = try #require(try app.stack.resume.load(id))
        #expect(before.receivedBytes > mebibyte && before.receivedBytes < size)
        await app.wait { app.job(id)?.receivedBytes == before.receivedBytes }
        let requests = try server.requests().count

        let fresh = server.url("disc.bin", size: size, seed: 7, ["etag": "v1", "fresh": "1"])
        let answer = try await browser.capture(fresh)
        #expect(answer.status == 201)
        #expect(answer.ids("duplicates") == [id])
        #expect(answer.ids("ids").isEmpty)
        #expect(app.model.boxes.count == 1)
        #expect(app.model.linkOffer == nil)

        await app.waitFor(.completed, id)
        #expect(app.model.boxes.count == 1)
        #expect(app.job(id)?.primaryURL == fresh)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == RangeContent(seed: 7, size: size).sha256)
        let later = try server.requests().dropFirst(requests)
        #expect(later.allSatisfy { $0.query.contains("fresh=1") })
        expectNothingSavedIsAskedForAgain(later, before)
        await app.quit()
    }

    /// The same name and another file: the half-done download keeps what it has, and the new link
    /// becomes a download of its own.
    @Test func aNewLinkForAnotherFileOfTheSameNameIsADownloadOfItsOwn() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let size = 16 * mebibyte
        let id = try await app.add(JobDraft(url: server.url("disc.bin", size: size, seed: 7, ["etag": "v1", "throttle": "1500000"]),
                                            origin: .manual))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > 2 * mebibyte }
        await app.model.queue.pause([id])
        await app.waitFor(.paused, id)
        let before = try #require(try app.stack.resume.load(id))

        let other = server.url("disc.bin", size: size, seed: 8, ["etag": "v2"])
        let answer = try await browser.capture(other)
        #expect(answer.ids("duplicates").isEmpty)
        #expect(answer.ids("ids").count == 1)

        #expect(app.model.alert?.title == "The new link is for a different file")
        #expect(app.status(id) == .paused)
        #expect(try app.stack.resume.load(id)?.receivedBytes == before.receivedBytes)
        #expect(app.model.boxes.count == 2)
        let added = try #require(app.model.boxes.keys.first { $0 != id })
        #expect(answer.ids("ids") == [added])
        await app.waitFor(.completed, added)
        #expect(try sha256(try #require(app.job(added)?.finalPath)) == RangeContent(seed: 8, size: size).sha256)
        await app.quit()
    }

    /// A new link for a file that is finished: nothing is downloaded until the owner says "Start Over".
    @Test func aNewLinkForAFinishedFileWaitsForTheOwner() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let browser = try await app.startServices()
        let id = try await app.add(JobDraft(url: server.url("done.bin", size: mebibyte, seed: 3), origin: .manual))
        await app.waitFor(.completed, id)
        let requests = try server.requests().count

        let answer = try await browser.capture(server.url("done.bin", size: mebibyte, seed: 3, ["fresh": "1"]))
        #expect(answer.ids("completed") == [id])
        #expect(answer.ids("ids").isEmpty)
        let offer = try #require(app.model.linkOffer)
        #expect(offer.job == id)
        #expect(app.model.boxes.count == 1)
        #expect(try server.requests().count == requests)

        await app.model.startOver(offer)
        await app.wait { app.model.boxes.count == 2 }
        let added = try #require(app.model.boxes.keys.first { $0 != id })
        await app.waitFor(.completed, added)
        #expect(FileManager.default.fileExists(atPath: try #require(app.job(id)?.finalPath)))
        #expect(app.job(added)?.finalPath != app.job(id)?.finalPath)
        await app.quit()
    }

    @Test func quitThenRelaunchResumesWithNothingLost() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        // At this speed the first download needs a minute more than the test wants from it.
        app.model.updateSettings {
            $0.maxRunningJobs = 1
            $0.globalLimit = 256 * 1024
            $0.limitEnabled = true
        }
        // Until then the queue would start the second one as well.
        await app.model.settingsSave?.value
        let size = 16 * mebibyte
        let running = try await app.add(JobDraft(url: server.url("a.bin", size: size, seed: 8), origin: .manual))
        await app.waitFor(.running, running)
        let queued = try await app.add(JobDraft(url: server.url("b.bin", size: 200_000, seed: 9), origin: .manual))
        await app.wait { (app.model.boxes[running]?.row.received ?? 0) > mebibyte / 2 }
        let seen = app.model.boxes[running]?.row.received ?? 0
        await app.quit()

        // What a relaunch finds: both queued, and every byte the owner had seen.
        let saved = try app.savedJobs()
        #expect(Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0.status) }) == [running: .queued, queued: .queued],
                "\(saved.map { ($0.name, $0.status, $0.receivedBytes) })")
        let state = try #require(try FileResumeStore(paths: app.paths).load(running))
        #expect(state.receivedBytes >= seen)
        #expect(FileManager.default.fileExists(atPath: state.partPath))
        let requests = try server.requests().count

        await app.launch()
        #expect(app.model.settings.maxRunningJobs == 1)
        #expect(app.model.alert == nil)
        app.model.updateSettings { $0.limitEnabled = false }
        await app.waitFor(.completed, running)
        await app.waitFor(.completed, queued)
        #expect(try sha256(try #require(app.job(running)?.finalPath)) == RangeContent(seed: 8, size: size).sha256)
        #expect(try sha256(try #require(app.job(queued)?.finalPath)) == RangeContent(seed: 9, size: 200_000).sha256)
        let later = try server.requests().dropFirst(requests).filter { $0.path.hasSuffix("a.bin") }
        #expect(!later.contains { $0.status == 200 })
        expectNothingSavedIsAskedForAgain(later, state)
        await app.quit()
    }

    @Test func failureThenRetrySucceeds() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        // Not there yet.
        let id = try await app.add(JobDraft(url: server.staticURL("late.bin"), origin: .manual))
        await app.waitFor(.failed, id)
        #expect(app.job(id)?.lastError?.code == "httpStatus")
        #expect(app.partFiles().isEmpty)

        let content = RangeContent(seed: 3, size: 300_000)
        try content.data(0..<content.size).write(to: server.staticDirectory.appending(path: "late.bin"))
        app.model.perform(.retry, on: [id])
        await app.waitFor(.completed, id)
        #expect(app.job(id)?.lastError == nil)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == content.sha256)
        await app.quit()
    }

    @Test func removeDeletesPartFileSidecarAndSecrets() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let url = server.url("private.bin", size: 16 * mebibyte, ["throttle": "1000000", "cookie": "session:s3cret"])
        let id = try await app.add(JobDraft(url: url, origin: .manual, secrets: JobSecrets(cookie: "session=s3cret")))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > mebibyte }
        #expect(try app.stack.secrets.get(.jobCookie(id)) == "session=s3cret")
        #expect(app.partFiles().count == 1)
        #expect(try app.stack.resume.load(id) != nil)

        app.model.requestRemove([id])
        app.model.confirmRemove(try #require(app.model.removal), keepPartFiles: false)
        await app.wait { app.model.boxes[id] == nil && app.partFiles().isEmpty }
        await app.model.queue.remove([], partFile: .delete)
        await app.wait { (try? app.stack.resume.load(id)) == .some(nil) && (try? app.stack.secrets.get(.jobCookie(id))) == .some(nil) }
        await app.quit()
        #expect(try app.savedJobs().isEmpty)
        #expect(try !String(contentsOf: app.paths.jobsFile, encoding: .utf8).contains("s3cret"))
        #expect(try FileSecretStore(paths: app.paths).get(.jobCookie(id)) == nil)
    }

    @Test func downloadAgainStartsFromZero() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let size = 12 * mebibyte
        let id = try await app.add(JobDraft(url: server.url("again.bin", size: size, seed: 4, ["throttle": "1500000"]), origin: .manual))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > 2 * mebibyte }
        await app.model.queue.pause([id])
        let requests = try server.requests().count
        await app.model.queue.restart([id])
        await app.waitFor(.completed, id)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == RangeContent(seed: 4, size: size).sha256)
        #expect(fetchedBytes(try server.requests().dropFirst(requests)) >= size)
        #expect(app.partFiles().isEmpty)
        await app.quit()
    }

    /// A server that cannot continue: the paused job says 0, and still completes.
    @Test func aDownloadWithoutRangesStartsOverAfterAPause() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        let size = 6 * mebibyte
        let id = try await app.add(JobDraft(url: server.url("whole.bin", size: size, seed: 6, ["throttle": "3000000", "norange": "1"]), origin: .manual))
        await app.wait { (app.model.boxes[id]?.row.received ?? 0) > mebibyte }
        await app.model.queue.pause([id])
        await app.wait { app.status(id) == .paused && app.job(id)?.receivedBytes == 0 }
        #expect(app.model.boxes[id]?.row.received == 0)
        #expect(app.job(id)?.totalBytes == size)
        #expect(app.job(id)?.warnings == [EngineWarning.notResumable.message])
        await app.model.queue.resume([id])
        await app.waitFor(.completed, id)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == RangeContent(seed: 6, size: size).sha256)
        await app.quit()
    }

    /// The question reaches the owner, and the answer the file.
    @Test func anExistingFileIsAskedAbout() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        await app.launch()
        app.model.updateSettings { $0.duplicatePolicy = .ask }
        try FileManager.default.createDirectory(at: app.paths.defaultDownloadDirectory, withIntermediateDirectories: true)
        let existing = app.paths.defaultDownloadDirectory.appending(path: "same.bin")
        try Data("old".utf8).write(to: existing)
        var asked: [String] = []
        app.model.services.prompts?.present = { name, _ in
            asked.append(name)
            return .replace
        }
        let id = try await app.add(JobDraft(url: server.url("same.bin", size: 50_000, seed: 1), origin: .manual))
        await app.waitFor(.completed, id)
        #expect(asked == ["same.bin"])
        #expect(try sha256(app.path(existing)) == RangeContent(seed: 1, size: 50_000).sha256)
        #expect(try String(contentsOf: app.actions.trash.appending(path: "same.bin"), encoding: .utf8) == "old")
        await app.quit()
    }

    // MARK: Proxy

    /// The password goes from Settings to the shared secret store, and from there to the engine.
    @Test func theProxyPasswordReachesTheEngine() async throws {
        let content = RangeContent(seed: 11, size: 40_000)
        let proxy = try await TestProxy(user: "me", password: "hunter2", body: content.data(0..<content.size))
        let app = try LiveApp()
        await app.launch()
        #expect(app.model.setProxy("http://me:hunter2@127.0.0.1:\(proxy.port)") == nil)
        await app.model.settingsSave?.value
        // Port 9 answers nobody: only the proxy can have sent the file. The system never uses a proxy
        // for 127.0.0.1 itself; names under `localhost` are this Mac too (RFC 6761).
        let id = try await app.add(JobDraft(url: URL(string: "http://files.localhost:9/via-proxy.bin")!, origin: .manual))
        await app.waitFor(.completed, id)
        #expect(try sha256(try #require(app.job(id)?.finalPath)) == content.sha256)
        #expect(proxy.refused > 0 && proxy.served > 0)
        await app.quit()
        #expect(try !String(contentsOf: app.paths.settingsFile, encoding: .utf8).contains("hunter2"))
    }

    // MARK: Import

    @Test func anImportPersistsAndAnAdoptedPartialCompletes() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        let size = 24 * mebibyte
        let folder = app.temporary.url.appending(path: "elsewhere", directoryHint: .isDirectory)
        let fixture = try HyperDMFixture(destination: folder)
        var partial = HyperDMFixture.Download(
            name: "carried.bin", url: server.url("carried.bin", size: size, seed: 12, ["etag": "v1"]).absoluteString,
            size: size, seed: 12, segments: HyperDMFixture.segments(total: size, count: 4, progress: 4 * mebibyte))
        partial.etag = "\"v1\""
        let missingFolder = app.temporary.url.appending(path: "not made yet", directoryHint: .isDirectory)
        let fresh = HyperDMFixture.Download(
            name: "fresh.bin", url: server.url("fresh.bin", size: 100_000, seed: 13).absoluteString, size: 100_000,
            fields: ["dest": .string(HyperDMFixture.path(missingFolder)), "cookie": .string("a=b")])
        try fixture.write([partial, fresh], settings: ["global_limit_bps": .int(3_000_000), "max_running_jobs": .int(7)])
        let before = try fixture.fingerprints()

        await app.launch()
        #expect(app.model.support.isFirstLaunch)
        // The app's own importer on the real stores, pointed at the made-up folder.
        var paths = app.paths
        paths.hyperDMDirectory = fixture.paths.hyperDMDirectory
        app.model.support.importer = LiveHyperDMImporter(
            paths: paths, queue: app.model.queue, settings: app.stack.settings, secrets: app.stack.secrets,
            resume: app.stack.resume, isHyperDMRunning: { false }, hyperDMVersion: { "0.10.9" })
        app.model.showImportSheet()
        let sheet = try #require(app.model.importSession)
        await sheet.load()
        let session = try #require(sheet.hyperDM)
        await sheet.startImport()
        guard case .finished(let report) = session.phase else { Issue.record("not finished: \(session.phase)"); return }
        #expect(report.hyperdmVersion == "0.10.9")
        #expect(report.jobs.map(\.result) == [.adopted, .imported])
        #expect((report.warnings ?? []).contains { $0.contains("It is switched off") })
        await app.quit()

        // Everything survives a relaunch.
        await app.launch()
        #expect(!app.model.support.isFirstLaunch)
        #expect(app.model.settings.maxRunningJobs == 7)
        #expect(app.model.settings.globalLimit == 3_000_000 && !app.model.settings.limitEnabled)
        #expect(app.model.settings.welcomeShown)
        await app.wait { app.model.boxes.count == 2 }
        let adopted = try #require(app.job(partial.id))
        #expect(adopted.origin == .hyperDM(adopted: true))
        #expect(adopted.receivedBytes > 0 && adopted.receivedBytes < size)
        #expect(try app.stack.secrets.get(.jobCookie(fresh.id)) == "a=b")

        await app.model.queue.resume([partial.id, fresh.id])
        await app.waitFor(.completed, partial.id)
        await app.waitFor(.completed, fresh.id)
        #expect(try sha256(try #require(app.job(partial.id)?.finalPath)) == RangeContent(seed: 12, size: size).sha256)
        #expect(app.job(fresh.id)?.finalPath?.hasPrefix(HyperDMFixture.path(missingFolder)) == true)
        #expect(fetchedBytes(try server.requests().filter { $0.path.hasSuffix("carried.bin") }) < size)
        #expect(try fixture.fingerprints() == before, "HyperDM's own files were changed")
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    /// A torrent that is complete where the other app has it, and one that is not. Neither is moved,
    /// although MacDM sorts what it finishes itself.
    @Test func torrentsOfAnotherAppStayWhereTheyAre() async throws {
        let app = try LiveApp()
        let home = app.temporary.url.appending(path: "home", directoryHint: .isDirectory)
        let state = home.appending(path: "Library/Application Support/Transmission", directoryHint: .isDirectory)
        for folder in [state.appending(path: "Torrents"), state.appending(path: "Resume"), app.paths.defaultDownloadDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var place = app.path(app.paths.defaultDownloadDirectory)
        if place.hasSuffix("/") { place.removeLast() }
        let done = TorrentFixture.single("done.mkv", size: 600_000, seed: 3)
        let unsure = TorrentFixture.multiple("Unsure", [.init(["a.mkv"], size: 300_000, seed: 4), .init(["b.mkv"], size: 5_000, seed: 5)])
        // Both have everything. Of the second one Transmission says that it has nothing.
        for (torrent, blocks) in [(done, "all"), (unsure, "none")] {
            try torrent.write(to: app.paths.defaultDownloadDirectory)
            try torrent.metainfo.write(to: state.appending(path: "Torrents/\(torrent.infoHashHex).torrent"))
            let text = TorrentFixture.text
            try (Data("d".utf8) + text("destination") + text(place) + text("progress") + Data("d".utf8) + text("blocks") + text(blocks) + Data("ee".utf8))
                .write(to: state.appending(path: "Resume/\(torrent.infoHashHex).resume"))
        }
        let before = [done, unsure].map { torrent in torrent.files.map { file in
            TorrentFixture.sha256(of: URL(filePath: place + "/" + torrent.name + (torrent.isSingleFile ? "" : "/" + file.path[0]))) } }

        await app.launch()
        app.model.updateSettings { $0.sortIntoCategoryFolders = true }
        await app.model.settingsSave?.value
        app.model.support.otherApps = LiveOtherAppImporter(paths: app.paths, homeDirectory: home, queue: app.model.queue, settings: app.stack.settings)
        app.model.showImportSheet()
        let sheet = try #require(app.model.importSession)
        await sheet.load()
        #expect(sheet.apps.rows.map(\.title) == ["Transmission"] && sheet.canImport)
        await sheet.startImport()
        guard case .finished(let summary) = sheet.apps.phase else { Issue.record("not finished: \(sheet.apps.phase)"); return }
        #expect(summary.imported == [.finishedTorrent: 1, .unfinishedTorrent: 1])
        await app.quit()

        await app.launch()
        await app.wait { app.model.boxes.count == 2 }
        let jobs = app.model.boxes.values.map(\.row.job)
        let whole = try #require(jobs.first { $0.name == "done.mkv" }), other = try #require(jobs.first { $0.name == "Unsure" })
        #expect(whole.status == .completed && !whole.isSeeding && other.status == .paused)
        await app.model.queue.resume([other.id])
        await app.waitFor(.completed, other.id)
        #expect(app.job(other.id)?.finalPath == place + "/Unsure")
        await app.model.queue.setSeeding([whole.id], active: true)
        await app.wait { app.job(whole.id)?.isSeeding == true }
        #expect(app.job(whole.id)?.origin == .otherApp(name: "Transmission"))
        await app.quit()
        let after = [done, unsure].map { torrent in torrent.files.map { file in
            TorrentFixture.sha256(of: URL(filePath: place + "/" + torrent.name + (torrent.isSingleFile ? "" : "/" + file.path[0]))) } }
        #expect(before == after && !after.joined().contains(nil))
        #expect(app.blocked.isEmpty)
    }

    /// The app dies while it imports. The next launch takes back the copy that the list knows nothing of,
    /// and an import that ends leaves nothing for a launch to look at.
    @Test func aLaunchTakesBackWhatACrashedImportMade() async throws {
        let app = try LiveApp()
        let home = app.temporary.url.appending(path: "home", directoryHint: .isDirectory)
        let torrents = home.appending(path: "Library/Application Support/Transmission/Torrents", directoryHint: .isDirectory)
        let resume = torrents.deletingLastPathComponent().appending(path: "Resume", directoryHint: .isDirectory)
        for folder in [torrents, resume, app.paths.defaultDownloadDirectory] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var place = app.path(app.paths.defaultDownloadDirectory)
        if place.hasSuffix("/") { place.removeLast() }
        let torrent = TorrentFixture.single("new.mkv", size: 600_000, seed: 3)
        try torrent.files[0].content.data(0..<100_000).write(to: URL(filePath: place + "/new.mkv.part"))
        try torrent.metainfo.write(to: torrents.appending(path: "\(torrent.infoHashHex).torrent"))
        try (Data("d".utf8) + TorrentFixture.text("destination") + TorrentFixture.text(place) + Data("e".utf8))
            .write(to: resume.appending(path: "\(torrent.infoHashHex).resume"))
        // What the crashed import left: a copy, and the journal that names it.
        let copy = place + "/new.mkv.macdmpart"
        try Data(count: 100_000).write(to: URL(filePath: copy))
        var info = stat()
        #expect(lstat(copy, &info) == 0)
        let journals = app.paths.dataDirectory.appending(path: "import-journal", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: true)
        try Data("{\"job\":\"\(UUID().uuidString)\",\"copy\":\"\(copy)\",\"device\":\(info.st_dev),\"inode\":\(info.st_ino)}\n".utf8)
            .write(to: journals.appending(path: "crashed.jsonl"))

        await app.launch()
        #expect(!FileManager.default.fileExists(atPath: copy) && !FileManager.default.fileExists(atPath: app.path(journals)))
        app.model.support.otherApps = LiveOtherAppImporter(paths: app.paths, homeDirectory: home, queue: app.model.queue, settings: app.stack.settings)
        app.model.showImportSheet()
        let sheet = try #require(app.model.importSession)
        await sheet.load()
        await sheet.startImport()
        await app.wait { app.model.boxes.count == 1 }
        // The list is on the disk, so nothing is left for a launch to look at.
        #expect(FileManager.default.fileExists(atPath: copy) && !FileManager.default.fileExists(atPath: app.path(journals)))
        await app.quit()
        await app.launch()
        await app.wait { app.model.boxes.count == 1 }
        #expect(FileManager.default.fileExists(atPath: copy))
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func aTorrentOfAnotherAppThatMacDMCompletesIsSorted() async throws {
        let app = try LiveApp()
        let home = app.temporary.url.appending(path: "home", directoryHint: .isDirectory)
        let torrents = home.appending(path: "Library/Application Support/Transmission/Torrents", directoryHint: .isDirectory)
        for folder in [torrents, app.paths.defaultDownloadDirectory] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Everything is there under the name of an unfinished file, so MacDM completes a copy of its own.
        let torrent = TorrentFixture.single("new.mkv", size: 600_000, seed: 3)
        let data = torrent.files[0].content.data(0..<600_000)
        try data.write(to: app.paths.defaultDownloadDirectory.appending(path: "new.mkv.part"))
        try torrent.metainfo.write(to: torrents.appending(path: "\(torrent.infoHashHex).torrent"))
        let resume = torrents.deletingLastPathComponent().appending(path: "Resume", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resume, withIntermediateDirectories: true)
        var place = app.path(app.paths.defaultDownloadDirectory)
        if place.hasSuffix("/") { place.removeLast() }
        try (Data("d".utf8) + TorrentFixture.text("destination") + TorrentFixture.text(place) + Data("e".utf8))
            .write(to: resume.appending(path: "\(torrent.infoHashHex).resume"))

        await app.launch()
        app.model.updateSettings { $0.sortIntoCategoryFolders = true }
        await app.model.settingsSave?.value
        app.model.support.otherApps = LiveOtherAppImporter(paths: app.paths, homeDirectory: home, queue: app.model.queue, settings: app.stack.settings)
        app.model.showImportSheet()
        let sheet = try #require(app.model.importSession)
        await sheet.load()
        await sheet.startImport()
        await app.wait { app.model.boxes.count == 1 }
        let id = try #require(app.model.boxes.keys.first)
        await app.model.queue.resume([id])
        await app.waitFor(.completed, id)
        #expect(app.job(id)?.finalPath == place + "/" + MacDMModels.Category.video.folderName + "/new.mkv")
        // Its own from here on: damage is repaired without asking.
        #expect(app.job(id)?.origin == .otherApp(name: "Transmission", ownsFiles: true))
        await app.quit()
        #expect(try Data(contentsOf: URL(filePath: place + "/new.mkv.part")) == data)
        #expect(app.blocked.isEmpty)
    }

    @Test func browserDownloadsPersistAndAPartialOneCompletes() async throws {
        let server = try await RangeServer.start()
        let app = try LiveApp()
        let size = 24 * mebibyte, received = 10 * mebibyte + 99
        let fixture = try BrowserFixture()
        try fixture.writeFile("done.zip")
        try fixture.writeFile("big.bin.crdownload", RangeContent(seed: 21, size: size).data(0..<received))
        try fixture.addChrome([
            .init(links: ["https://files.example.com/done.zip"], target: "done.zip"),
            .init(state: .interrupted, links: [server.url("big.bin", size: size, seed: 21, ["etag": "v1"]).absoluteString],
                  target: "big.bin", current: "big.bin.crdownload", received: received, total: size, ended: nil, etag: "\"v1\""),
        ])
        let before = try fixture.fingerprints()

        await app.launch()
        app.model.support.browserImporter = LiveBrowserImporter(
            paths: app.paths, supportDirectory: fixture.support, queue: app.model.queue, settings: app.stack.settings,
            resume: app.stack.resume, isRunning: { _ in false })
        app.model.showBrowserImport()
        let session = try #require(app.model.browserImport)
        await session.load()
        await session.startImport()
        guard case .finished(let summary) = session.phase else { Issue.record("not finished: \(session.phase)"); return }
        #expect(summary.imported == [.finished: 1, .unfinished: 1] && summary.continued == 1)
        await app.quit()

        await app.launch()
        await app.wait { app.model.boxes.count == 2 }
        let jobs = app.model.boxes.values.map(\.row.job)
        let done = try #require(jobs.first { $0.name == "done.zip" }), big = try #require(jobs.first { $0.name == "big.bin" })
        #expect(done.status == .completed && done.finalPath == fixture.downloads + "/done.zip")
        #expect(big.status == .paused && big.origin == .browserHistory(name: "Google Chrome", adopted: true))
        #expect(try server.requests().isEmpty, "nothing is fetched before the owner resumes it")
        await app.model.queue.resume([big.id])
        await app.waitFor(.completed, big.id)
        #expect(try sha256(try #require(app.job(big.id)?.finalPath)) == RangeContent(seed: 21, size: size).sha256)
        let asked = try server.requests().filter { $0.range != "bytes=0-0" }.compactMap(\.first)
        #expect(!asked.isEmpty && asked.allSatisfy { $0 >= big.receivedBytes }, "what the browser had is not fetched again: \(asked)")
        #expect(try fixture.fingerprints() == before, "the browser's own files were changed")
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    // MARK: Launch

    @Test func aDamagedListIsReportedOnceAndItsSidecarsStay() async throws {
        let app = try LiveApp()
        try FileManager.default.createDirectory(at: app.paths.resumeDirectory, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: app.paths.jobsFile)
        let sidecar = try oldSidecar(app)
        await app.launch()
        #expect(app.model.alert?.detail.contains("jobs.corrupt-") == true)
        #expect(FileManager.default.fileExists(atPath: app.path(sidecar)))
        #expect(await app.model.queue.takeLaunchNotices().isEmpty)
        await app.quit()
        await app.launch()
        #expect(app.model.alert == nil)
        await app.quit()
    }

    @Test func oldSidecarsWithoutAJobAreDeletedAtLaunch() async throws {
        let app = try LiveApp()
        try FileManager.default.createDirectory(at: app.paths.resumeDirectory, withIntermediateDirectories: true)
        let sidecar = try oldSidecar(app)
        await app.launch()
        #expect(app.model.alert == nil)
        #expect(!FileManager.default.fileExists(atPath: app.path(sidecar)))
        await app.quit()
    }

    private func oldSidecar(_ app: LiveApp) throws -> URL {
        let id = UUID()
        try FileResumeStore(paths: app.paths).save(ResumeState(jobID: id, partPath: "/nonexistent/x.macdmpart", total: 1, segments: []))
        let files = try FileManager.default.contentsOfDirectory(at: app.paths.resumeDirectory, includingPropertiesForKeys: nil)
        let file = try #require(files.first { $0.lastPathComponent.hasPrefix(id.uuidString) })
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86_400)], ofItemAtPath: app.path(file))
        return file
    }

    /// The model's own copy knows nothing of what another writer stored.
    @Test func aSettingsChangeKeepsWhatAnotherWriterStored() async throws {
        let app = try LiveApp()
        await app.launch()
        let feed = Feed(url: URL(string: "https://feeds.example.com/a")!)
        try await app.stack.settings.update { $0.feeds = [feed] }
        #expect(app.model.settings.feeds.isEmpty)
        for count in 1...20 { app.model.updateSettings { $0.maxRunningJobs = count } }
        #expect(app.model.settings.maxRunningJobs == 20)
        await app.model.settingsSave?.value
        #expect(app.model.settings.feeds == [feed] && app.model.settings.maxRunningJobs == 20)
        await app.quit()
        let stored = try await FileSettingsStore(paths: app.paths).load()
        #expect(stored.feeds == [feed] && stored.maxRunningJobs == 20)
    }

    @Test func damagedSettingsAreSetAside() async throws {
        let app = try LiveApp()
        try FileManager.default.createDirectory(at: app.paths.dataDirectory, withIntermediateDirectories: true)
        try Data("{\"maxRunningJobs\":\"many\"}".utf8).write(to: app.paths.settingsFile)
        await app.launch()
        #expect(app.model.isReady)
        #expect(app.model.alert?.detail.contains("settings.corrupt-") == true)
        #expect(app.model.settings == Settings(paths: app.paths))
        app.model.updateSettings { $0.maxRunningJobs = 4 }
        await app.quit()
        await app.launch()
        #expect(app.model.alert == nil)
        #expect(app.model.settings.maxRunningJobs == 4)
        await app.quit()
    }

    /// The services the app really starts with, live network monitor included.
    @Test func theFactoryBuildsOneSharedStack() async throws {
        let temporary = try TemporaryDirectory()
        let paths = temporary.paths
        let services = QueueFactory.live(paths: paths, secrets: FileSecretStore(paths: paths), announcesDownloads: false)
        let stack = try #require(services.stack)
        let support = SupportServices.make(for: services)
        #expect(support.isFirstLaunch)
        #expect(support.paths.dataDirectory == paths.dataDirectory)
        #expect(support.secrets as? FileSecretStore === stack.secrets as? FileSecretStore)
        #expect(support.hostProfiles as? FileHostProfileStore === stack.hostProfiles)
        #expect(services.settings as? FileSettingsStore === stack.settings)
        #expect(services.sample == nil)
        try await services.queue.start()
        #expect(await services.queue.allJobs().isEmpty)
        await services.queue.shutDown()
    }

    /// The disk is full on quit.
    @Test func aFailedFinalSaveIsTold() async throws {
        let temporary = try TemporaryDirectory()
        let paths = temporary.paths
        let services = QueueFactory.live(paths: paths, secrets: FileSecretStore(paths: paths), announcesDownloads: false)
        let model = AppModel(services: services, defaults: nil)
        await model.start()
        var draft = JobDraft(url: URL(string: "http://127.0.0.1:9/a.bin")!, origin: .manual)
        draft.startPaused = true
        #expect(await services.queue.add([draft]).count == 1)
        var full = AtomicFile.Disk()
        full.write = { _, _ in errno = ENOSPC; return -1 }
        await AtomicFile.$disk.withValue(full) {
            await model.shutDown()
            #expect(await model.saveBeforeQuitting()?.contains("full") == true)
        }
        #expect(!FileManager.default.fileExists(atPath: paths.jobsFile.path(percentEncoded: false)))
        // "Try Again", once there is room.
        #expect(await model.saveBeforeQuitting() == nil)
        #expect(try await FileJobStore(paths: paths).loadAll().count == 1)
    }

    @Test func testsAndSampleRunsNeverGetTheRealQueue() {
        #expect(QueueFactory.make(environment: ["XCTestConfigurationFilePath": "x"], sampleData: nil).stack == nil)
        #expect(QueueFactory.make(environment: ["MACDM_DATA_DIR": "/nonexistent/data"], sampleData: "0").sample != nil)
        let live = QueueFactory.make(environment: ["MACDM_DATA_DIR": "/nonexistent/data"], sampleData: nil)
        #expect(live.sample == nil)
        #expect(live.stack?.secrets is FileSecretStore)
    }

    @Test func theDescriptorLimitIsRaised() {
        #expect(Launch.raiseDescriptorLimit() >= 1_024)
        var limit = rlimit()
        #expect(getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur >= 1_024)
    }

    @Test func theHyperDMVersionIsReadFromItsBundle() throws {
        let temporary = try TemporaryDirectory()
        let app = temporary.url.appending(path: "Made Up.app")
        #expect(LiveHyperDMImporter.version(ofApp: app) == nil)
        try FileManager.default.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        for (value, expected) in [("0.10.9", "0.10.9"), ("", nil), ("1 <b>", nil), (String(repeating: "1", count: 65), nil)] as [(String, String?)] {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": value], format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            #expect(LiveHyperDMImporter.version(ofApp: app) == expected)
        }
        try Data("junk".utf8).write(to: app.appending(path: "Contents/Info.plist"))
        #expect(LiveHyperDMImporter.version(ofApp: app) == nil)
    }
}

@MainActor
struct OwnerPromptTests {
    private let job = Job(name: "a", sources: [], destinationDirectory: "/nonexistent")
    private let file = URL(filePath: "/nonexistent/a")

    @Test func questionsAreAskedOneAtATime() async {
        let prompts = OwnerPrompts()
        var open = 0, most = 0, asked = 0
        prompts.present = { _, _ in
            open += 1
            asked += 1
            most = max(most, open)
            try? await Task.sleep(for: .milliseconds(10))
            open -= 1
            return .skip
        }
        await withTaskGroup(of: DuplicateChoice.self) { group in
            for _ in 0..<5 { group.addTask { await prompts.duplicate(job: job, existing: file) } }
            for await choice in group { #expect(choice == .skip) }
        }
        #expect(most == 1 && asked == 5)
    }

    @Test func aCancelledQuestionIsNotAsked() async {
        let prompts = OwnerPrompts()
        var asked = 0
        prompts.present = { _, _ in
            asked += 1
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return .keepBoth
        }
        let first = Task { await prompts.duplicate(job: job, existing: file) }
        while asked == 0 { await Task.yield() }
        let second = Task { await prompts.duplicate(job: job, existing: file) }
        second.cancel()
        first.cancel()
        #expect(await first.value == .keepBoth)
        #expect(await second.value == .keepBoth)
        #expect(asked == 1)
    }
}
