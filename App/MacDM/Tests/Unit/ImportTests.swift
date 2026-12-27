import CryptoKit
import Foundation
import MacDMImport
import MacDMModels
import MacDMStore
import Synchronization
import Testing
@testable import MacDM

final class FakeImporter: HyperDMImporting {
    struct State {
        var available = true
        var plan: ImportPlan = ImportPlan(hyperDMWasRunning: false, jobs: [], settings: Settings())
        var error: ImportError?
        var repeated = false
        var events: [ImportEvent] = []
        var committed: [ImportOptions] = []
        var plans = 0
        var report: ImportReport?
    }

    private let state = Mutex(State())

    subscript<Value: Sendable>(_ keyPath: WritableKeyPath<State, Value> & Sendable) -> Value {
        get { state.withLock { $0[keyPath: keyPath] } }
        set { state.withLock { $0[keyPath: keyPath] = newValue } }
    }

    func isAvailable() async -> Bool { self[\.available] }
    func makePlan() async throws -> ImportPlan {
        self[\.plans] += 1
        if let error = self[\.error] { throw error }
        return self[\.plan]
    }
    func commit(_ plan: ImportPlan, options: ImportOptions) async -> AsyncStream<ImportEvent> {
        self[\.committed].append(options)
        let events = self[\.events]
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
    func lastReport() async -> ImportReport? { self[\.report] }
    func isRepeatImport() async -> Bool { self[\.repeated] }
}

@MainActor
struct ImportTests {
    private let fixture = Fixture()

    private func candidate(needsFullCopy: Bool = false) -> AdoptionCandidate {
        let file = URL(filePath: "/nonexistent/a.part")
        let meta = HyperDMMeta(url: "https://files.example.com/a", total: 1_000, etag: "\"a\"", lastModified: nil,
                               dest: "/nonexistent/a", segments: [])
        return AdoptionCandidate(partFile: file, metaFile: file, meta: meta, recordedBytes: 400,
                                 needsFullCopy: needsFullCopy)
    }

    /// One download of each result kind.
    private func plan(running: Bool = false, needsFullCopy: Bool = false) -> ImportPlan {
        ImportPlan(hyperDMWasRunning: running, jobs: [
            PlannedJob(job: fixture.job("a.rar", .paused),
                       action: running ? .importFresh(reason: "Quit Hyper Download Manager to carry over partial downloads")
                           : .adopt(candidate(needsFullCopy: needsFullCopy))),
            PlannedJob(job: fixture.job("b.rar", .paused), action: .importFresh(reason: "No partial file")),
            PlannedJob(job: fixture.job("c.rar", .paused), action: .skip(reason: "Already in MacDM")),
        ], settings: Settings(), settingsImported: ["download_dir"])
    }

    private var report: ImportReport {
        ImportReport(date: Date(timeIntervalSince1970: 0), hyperdmVersion: nil, hyperdmWasRunning: false,
                     settingsImported: 2, settingsSkipped: [], jobs: [
                         .init(id: UUID(), name: "a.rar", result: .adopted, adoptedBytes: 400),
                         .init(id: UUID(), name: "b.rar", result: .imported),
                         .init(id: UUID(), name: "c.rar", result: .skipped),
                     ], unmappedKeys: [])
    }

    private func session(_ importer: FakeImporter) async -> ImportSession {
        let session = ImportSession(importer: importer)
        await session.load()
        return session
    }

    @Test func U10_thePreviewShowsTheThreeResultKinds() async {
        let importer = FakeImporter()
        importer[\.plan] = plan()
        let session = await session(importer)
        #expect(session.phase == .preview)
        #expect(session.subtitle == "3 downloads and your settings")
        #expect(session.rows.map(\.result) == [
            .resume(from: 400, of: 1_000), .fresh(reason: "No partial file"), .skip(reason: "Already in MacDM"),
        ])
        #expect(session.rows[0].title.hasPrefix("Import and continue from "))
        #expect(session.rows[1].title == "Import, start from the beginning")
        #expect(session.rows[2].title == "Skip")
        #expect(session.canImport)
        #expect(session.options == ImportOptions())
    }

    @Test func turningOffContinuingChangesTheRows() async {
        let importer = FakeImporter()
        importer[\.plan] = plan()
        let session = await session(importer)
        session.continuePartials = false
        #expect(session.rows[0].result == .fresh(reason: "Continuing partial downloads is turned off"))
        #expect(!session.options.adoptPartialFiles)
    }

    @Test func aFullCopyNeedsTheOwnersAgreement() async {
        let importer = FakeImporter()
        importer[\.plan] = plan(needsFullCopy: true)
        let session = await session(importer)
        let id = session.rows[0].id
        #expect(session.rows[0].copySize == 1_000)
        #expect(session.rows[0].title == "Import, start from the beginning")
        session.copies = [id]
        #expect(session.rows[0].result == .resume(from: 400, of: 1_000))
        #expect(session.options.allowFullCopy == [id])
    }

    @Test func whileHyperDMRunsNothingIsContinuedUntilCheckAgain() async {
        let importer = FakeImporter()
        importer[\.plan] = plan(running: true)
        let session = await session(importer)
        #expect(session.isHyperDMRunning)
        #expect(!session.options.adoptPartialFiles)
        #expect(session.canImport)
        importer[\.plan] = plan()
        await session.load()
        #expect(!session.isHyperDMRunning)
        #expect(session.options.adoptPartialFiles)
        #expect(importer[\.plans] == 2)
    }

    @Test func aRepeatImportKeepsSettingsUnlessAsked() async {
        let importer = FakeImporter()
        var repeated = plan()
        repeated.jobs = [repeated.jobs[2]]
        importer[\.plan] = repeated
        importer[\.repeated] = true
        let session = await session(importer)
        #expect(session.isRepeat)
        #expect(!session.options.importSettings)
        #expect(!session.canImport, "everything is already here")
        session.replaceSettings = true
        #expect(session.options.importSettings && session.options.replaceExistingSettings)
        #expect(session.canImport)
    }

    @Test func committingReportsTheResult() async {
        let importer = FakeImporter()
        importer[\.plan] = plan()
        let report = report
        importer[\.events] = [.adopting(importer[\.plan].jobs[0].id), .finished(report)]
        let session = await session(importer)
        session.importSettings = false
        await session.commit()
        #expect(session.phase == .finished(report))
        #expect(importer[\.committed] == [ImportOptions(importSettings: false)])
        #expect(ImportWording.totals(report) == "Continued: 1. Imported: 1. Skipped: 1.")
        await session.commit()
        #expect(importer[\.committed].count == 1, "a finished sheet does not import again")
    }

    @Test func failuresAreShown() async {
        let importer = FakeImporter()
        importer[\.plan] = plan()
        importer[\.events] = [.failed(JobError(code: "importFailed", message: "Nothing was imported."))]
        let session = await session(importer)
        await session.commit()
        #expect(session.phase == .failed("Nothing was imported."))
        importer[\.error] = .unreadable("bad")
        await session.load()
        guard case .failed = session.phase else {
            Issue.record("expected a failure")
            return
        }
    }

    /// "Not Now" holds for this launch only, first or later.
    @Test(arguments: [true, false])
    func theImportIsOfferedOncePerLaunch(firstLaunch: Bool) async {
        fixture.useSupport(firstLaunch: firstLaunch)
        await fixture.model.offerImportIfNeeded()
        #expect(fixture.model.importSession != nil)
        fixture.model.importSession = nil
        await fixture.model.offerImportIfNeeded()
        #expect(fixture.model.importSession == nil)
    }

    @Test(arguments: [(false, true), (true, false)])
    func noOfferWithout(available: Bool, offers: Bool) async {
        let fixture = Fixture()
        let importer = FakeImporter()
        importer[\.available] = available
        fixture.useSupport(importer: importer, offers: offers)
        await fixture.model.offerImportIfNeeded()
        #expect(fixture.model.importSession == nil)
    }

    @Test func dontAskAgainIsRemembered() async {
        fixture.useSupport()
        fixture.model.stopOfferingImport()
        await fixture.eventuallyStored { !$0.offerHyperDMImport }
        await fixture.model.offerImportIfNeeded()
        #expect(fixture.model.importSession == nil)
    }

    @Test func importedSettingsReachTheModel() async {
        let importer = FakeImporter()
        importer[\.plan] = plan()
        importer[\.events] = [.finished(report)]
        fixture.useSupport(importer: importer)
        fixture.model.showImportSheet()
        guard let session = fixture.model.importSession else {
            Issue.record("no sheet")
            return
        }
        await session.load()
        var imported = await fixture.stored()
        imported.maxRunningJobs = 7
        await fixture.model.services.settings.save(imported)
        await session.commit()
        #expect(fixture.model.settings.maxRunningJobs == 7)
        #expect(!fixture.model.settings.offerHyperDMImport)
    }

    /// The real importer behind the protocol, on a made-up HyperDM folder in a temporary directory.
    @Test func theRealImporterPreviewsAndImportsAFixture() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "macdm-import-\(UUID().uuidString)",
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(dataDirectory: root.appending(path: "data", directoryHint: .isDirectory),
                             hyperDMDirectory: root.appending(path: "hyperdm", directoryHint: .isDirectory),
                             defaultDownloadDirectory: root.appending(path: "downloads", directoryHint: .isDirectory))
        for directory in [paths.dataDirectory, paths.hyperDMDirectory, paths.defaultDownloadDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var destination = paths.defaultDownloadDirectory.path(percentEncoded: false)
        if destination.hasSuffix("/") { destination.removeLast() }
        let jobs = [("one.rar", "https://files.example.com/one"), ("two.rar", "ftp://files.example.com/two")]
        let state: [String: Any] = [
            "jobs": jobs.map { name, url in
                ["id": UUID().uuidString, "name": name, "url": url, "dest": destination, "size": 4_194_304,
                 "status": ["kind": "paused"]] as [String: Any]
            },
            "settings": ["max_running_jobs": 5],
        ]
        try JSONSerialization.data(withJSONObject: state)
            .write(to: paths.hyperDMDirectory.appending(path: "state.json"))

        let importer = LiveHyperDMImporter(paths: paths, queue: fixture.queue, settings: fixture.model.services.settings,
                                           secrets: FakeSecrets(), resume: FileResumeStore(paths: paths),
                                           isHyperDMRunning: { false })
        #expect(await importer.isAvailable())
        let session = await session(importer: importer)
        #expect(session.rows.map(\.name) == ["one.rar", "two.rar"])
        #expect(session.rows[0].result == .fresh(reason: "No partial file"))
        #expect(session.rows[1].isSkipped)
        await session.commit()
        guard case .finished(let report) = session.phase else {
            Issue.record("not finished: \(session.phase)")
            return
        }
        #expect(report.jobs.map(\.result) == [.imported, .skipped])
        #expect(await fixture.queue.allJobs().map(\.name) == ["one.rar"])
        #expect(await importer.lastReport()?.jobs.count == 2)
        #expect(await importer.isRepeatImport())
        #expect(await fixture.stored().maxRunningJobs == 5)

        let again = await self.session(importer: importer)
        #expect(again.rows.filter { !$0.isSkipped }.isEmpty)
        #expect(!again.canImport)
    }

    private func session(importer: any HyperDMImporting) async -> ImportSession {
        let session = ImportSession(importer: importer)
        await session.load()
        return session
    }
}
