import Foundation
import MacDMImport
import Testing
@testable import MacDM

@MainActor
struct OtherAppImportTests {
    private let fixture = Fixture()
    private let apps = FakeOtherApps()
    private let hyperDM = FakeImporter()

    init() {
        hyperDM[\.available] = false
        apps[\.scan] = OtherAppSamples.scan
        apps[\.summary] = OtherAppSamples.summary
    }

    private func open() throws -> ManagerImportSession {
        fixture.useSupport(importer: hyperDM, otherApps: apps)
        fixture.model.showImportSheet()
        return try #require(fixture.model.importSession)
    }

    @Test func everythingIsCountedBeforeAnyImport() async throws {
        let session = try open()
        #expect(!session.canImport && !session.isEmpty, "nothing has been looked at yet")
        await session.load()
        #expect(session.hyperDM == nil && session.canImport && !session.isEmpty && !session.isFinished)
        #expect(session.apps.rows.map(\.title) == ["Transmission", "qBittorrent", "Deluge", "aria2", "Motrix"])
        #expect(session.apps.rows.map(\.canImport) == [true, true, false, false, true])
        #expect(session.apps.rows[0].detail == "Complete torrents: 1,204, Unfinished torrents: 6")
        #expect(session.apps.rows[2].detail == "Nothing new to import")
        #expect(session.apps.rows[3].isProblem && session.apps.rows[3].detail == OtherAppProblem.noSession.message)
        #expect(session.apps.selected == [.transmission, .qBittorrent, .motrix])
        #expect(session.apps.leftOut == [.alreadyInMacDM: 9, .noTorrent: 1, .unsupportedLink: 2])
        #expect(apps[\.imported].isEmpty)
    }

    /// Stop, close the sheet, quit: what the import made is still being taken back.
    @Test func quittingWaitsForAnImportThatWasStoppedAndClosed() async throws {
        let session = try open()
        await session.load()
        apps[\.hangs] = true
        apps[\.holds] = true
        let work = Task { await session.startImport() }
        await fixture.eventually { session.apps.phase == .importing && apps[\.imported].count == 1 }
        // As the sheet does when it goes.
        session.close()
        fixture.model.importSession = nil
        var hasQuit = false
        let quit = Task {
            await fixture.model.shutDown()
            hasQuit = true
        }
        await fixture.eventually { apps[\.stopped] == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!hasQuit && apps[\.tidied] == 0)
        apps[\.holds] = false
        await quit.value
        #expect(hasQuit && apps[\.tidied] == 1)
        _ = await work.value
    }

    @Test func quittingWaitsForABrowserImportThatWasStoppedAndClosed() async throws {
        let browsers = FakeBrowserImporter()
        fixture.useSupport(importer: hyperDM, browsers: browsers, otherApps: apps)
        fixture.model.showBrowserImport()
        let session = try #require(fixture.model.browserImport)
        browsers[\.hangs] = true
        browsers[\.holds] = true
        let work = Task { await session.load() }
        await fixture.eventually { session.phase == .scanning }
        session.cancel()
        fixture.model.browserImport = nil
        var hasQuit = false
        let quit = Task {
            await fixture.model.shutDown()
            hasQuit = true
        }
        await fixture.eventually { browsers[\.stopped] == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!hasQuit)
        browsers[\.holds] = false
        await quit.value
        #expect(hasQuit)
        _ = await work.value
    }

    @Test func onlyWhatWasChosenIsImported() async throws {
        let session = try open()
        await session.load()
        session.apps.selected = []
        #expect(!session.canImport)
        session.apps.selected = [.motrix, .aria2]
        #expect(await session.startImport())
        #expect(apps[\.imported] == [[.motrix, .aria2]] && session.apps.phase == .finished(OtherAppSamples.summary))
        #expect(session.isFinished && !session.canImport)
    }

    @Test func nothingFoundIsSaid() async throws {
        apps[\.scan] = OtherAppScan()
        let session = try open()
        await session.load()
        #expect(session.isEmpty && !session.canImport)
        #expect(OtherAppWording.known == "HyperDM, Transmission, qBittorrent, Deluge, aria2, and Motrix")
    }

    @Test func anImportThatFailsSaysThatNothingWasAdded() async throws {
        let session = try open()
        await session.load()
        apps[\.fails] = true
        await session.startImport()
        guard case .failed(let message) = session.apps.phase else { Issue.record("expected a failure"); return }
        #expect(message.contains("nothing was added"))
        apps[\.fails] = false
        await session.apps.load()
        #expect(session.canImport)
    }

    @Test func stoppingGoesBackToTheChoice() async throws {
        let session = try open()
        await session.load()
        apps[\.hangs] = true
        apps[\.progress] = [.adding(name: "Album", fraction: 0.25)]
        let work = Task { await session.startImport() }
        await fixture.eventually { session.apps.progressFraction != nil }
        #expect(session.canStop && session.apps.progressText == "Adding “Album”…" && session.apps.progressFraction == 0.25)
        session.apps.cancel()
        #expect(await !work.value)
        #expect(session.canImport && apps[\.stopped] == 1)
    }

    @Test func theWordsFitTheNumbers() {
        #expect(OtherAppWording.total(OtherAppImportSummary()) == "Nothing new was imported")
        #expect(OtherAppWording.total(OtherAppImportSummary(imported: [.finished: 1])) == "1 download was imported")
        #expect(OtherAppWording.total(OtherAppSamples.summary) == "1,271 downloads were imported")
        #expect(Set(OtherAppLeftOutReason.allCases.map(OtherAppWording.reason)).count == OtherAppLeftOutReason.allCases.count)
        #expect(Set(OtherAppDownloadKind.allCases.map(OtherAppWording.title)).count == OtherAppDownloadKind.allCases.count)
    }
}
