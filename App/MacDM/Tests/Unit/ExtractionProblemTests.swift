import Foundation
import MacDMModels
import MacDMTestSupport
import SwiftUI
import Testing
@testable import MacDM

@MainActor
@Suite(.serialized)
struct ExtractionProblemTests {
    @Test func theRowSaysThatAnArchiveWasNotExtracted() {
        let fixture = Fixture()
        var job = fixture.job("a.zip", .completed)
        job.finalPath = "/nonexistent/a.zip"
        #expect(!JobRow(job: job).hasExtractionProblem && JobRow(job: job).statusNote == nil)
        job.extraction = ExtractionResult(problem: "“a.zip” is damaged and was not extracted.")
        let row = JobRow(job: job)
        #expect(row.hasExtractionProblem && row.statusNote == job.extraction?.problem && row.wasNotExtracted && !row.isError)
        fixture.show([job])
        fixture.model.settings.compactRows = true
        for view in [AnyView(NameCell(box: RowBox(row), model: fixture.model)), AnyView(DetailsView(model: fixture.model, box: RowBox(row)))] { draw(view) }
        job.extraction = ExtractionResult(folder: "/nonexistent/Set")
        #expect(JobRow(job: job).statusNote == "Extracted to “Set”" && !JobRow(job: job).hasExtractionProblem)
        job.extraction?.problem = "2 links were left out."
        #expect(JobRow(job: job).statusNote == "Extracted to “Set”. 2 links were left out.")
        #expect(JobRow(job: job).hasExtractionProblem && !JobRow(job: job).wasNotExtracted)
        job.status = .queued
        #expect(!JobRow(job: job).hasExtractionProblem)
    }

    @Test func showInFinderRevealsTheArchiveAndItsFolder() throws {
        let fixture = Fixture()
        let directory = try TemporaryDirectory()
        let archive = directory.url.appending(path: "a.zip"), folder = directory.url.appending(path: "a", directoryHint: .isDirectory)
        try Data("x".utf8).write(to: archive)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var job = fixture.job("a.zip", .completed)
        job.finalPath = archive.path(percentEncoded: false)
        job.extraction = ExtractionResult(folder: folder.path(percentEncoded: false))
        fixture.show([job])
        fixture.model.perform(.showInFinder, on: [job.id])
        #expect(fixture.system.revealed.map(\.lastPathComponent) == ["a.zip", "a"])
        // The archive went to the Trash after it was extracted.
        try FileManager.default.removeItem(at: archive)
        fixture.system.revealed = []
        fixture.model.perform(.showInFinder, on: [job.id])
        #expect(fixture.system.revealed.map(\.lastPathComponent) == ["a"])
    }

    @Test func theDetailsAndTheAddSheetLayOut() {
        let fixture = Fixture()
        for status in JobStatus.allCases {
            var job = fixture.job("a.zip", status)
            job.warnings = ["2 links were left out."]
            job.extraction = ExtractionResult(folder: "/nonexistent/a", problem: "2 links were left out.")
            draw(DetailsView(model: fixture.model, box: RowBox(JobRow(job: job))))
        }
        fixture.model.showAddSheet()
        if let request = fixture.model.addRequest { draw(AddSheet(model: fixture.model, request: request)) } else { Issue.record("No sheet") }
    }

    /// Through the whole app: a damaged archive is told of, marked, and settled by "Extract".
    @Test func aDamagedArchiveIsToldMarkedAndSettled() async throws {
        let server = try await RangeServer.start()
        try Data(repeating: 7, count: 5_000).write(to: server.staticDirectory.appending(path: "broken.zip"))
        let app = try LiveApp()
        await app.launch()
        app.model.updateSettings { $0.autoExtract = true }
        let centre = FakeCentre(), time = ManualDesktopClock()
        app.model.installDesktop(DesktopDependencies(
            pasteboard: SpyPasteboard(), notifications: centre, dockTile: FakeDockTile(), loginItem: FakeLoginItem(), clock: time.clock))
        _ = try await app.startServices()
        let id = try await app.add(JobDraft(url: server.staticURL("broken.zip"), origin: .manual))
        await app.waitFor(.completed, id)
        #expect(app.job(id)?.extraction?.problem?.contains("broken.zip") == true)
        await app.wait { centre.posted.contains { $0.title == "Archive Not Extracted" && $0.jobID == id } }

        // Still wrong: the alert says so and the row goes on saying it.
        app.model.perform(.extract, on: [id])
        await app.wait { app.model.alertMessage != nil }
        #expect(app.job(id)?.extraction?.problem != nil)
        app.model.alertMessage = nil

        // A good one in its place, made without any tool: an empty stored file "a".
        let good: [UInt8] = [0x50, 0x4B, 3, 4, 10, 0, 0, 0, 0, 0, 0, 0, 0x21, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0x61]
            + [0x50, 0x4B, 1, 2, 10, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0x21, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0, 0x61]
            + [0x50, 0x4B, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 47, 0, 0, 0, 31, 0, 0, 0, 0, 0]
        try Data(good).write(to: URL(filePath: try #require(app.job(id)?.finalPath)))
        app.model.perform(.extract, on: [id])
        await app.wait { app.job(id)?.extraction?.folder != nil }
        #expect(app.job(id)?.extraction?.problem == nil)
        #expect(app.model.alertMessage == nil && centre.posted.count { $0.title == "Archive Not Extracted" } == 1)
        await app.quit()
    }
}
