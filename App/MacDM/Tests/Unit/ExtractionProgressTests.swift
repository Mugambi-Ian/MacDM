import Foundation
import MacDMModels
import SwiftUI
import Testing
@testable import MacDM

/// "Extract" on a finished archive can take as long as the download did: the row says how far it
/// has got, and it can be stopped.
@MainActor
struct ExtractionProgressTests {
    private let fixture = DesktopFixture()
    private var model: AppModel { fixture.model }
    private var queue: SpyQueue { fixture.queue }

    private func archive(_ name: String = "disc.part01.rar") -> Job {
        var job = fixture.job(name, .completed)
        job.extraction = ExtractionResult(problem: "“\(name)” was not extracted. Not enough space.")
        model.handle(.jobChanged(job))
        return job
    }

    private func row(_ job: Job) -> JobRow? { model.boxes[job.id]?.row }

    private func eventually(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time", sourceLocation: sourceLocation)
    }

    @Test func theRowSaysHowFarExtractingHasGot() async throws {
        let job = archive()
        #expect(row(job)?.hasExtractionProblem == true)

        model.perform(.extract, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id] }
        // Nothing is claimed before the extraction itself has begun.
        #expect(row(job)?.isExtracting == false)

        await queue.tell(.stage(.extracting))
        await eventually { row(job)?.extracting == 0 }
        // What the last attempt said is taken from the download itself, not only hidden in the row.
        await eventually { await queue.extractionsBegun == [job.id] }
        #expect(await queue.extractionFolders == [nil])
        var shown = try #require(row(job))
        #expect(shown.isExtracting && shown.statusNote == "Extracting…")
        #expect(shown.fileWorkText == "Extracting \(Format.percent(0))")
        // What went wrong last time is not shown beside the new attempt.
        #expect(!shown.hasExtractionProblem && !shown.wasNotExtracted)

        await queue.tell(.fraction(0.437))
        await eventually { row(job)?.extracting == 0.43 }
        shown = try #require(row(job))
        #expect(shown.fileWorkText == "Extracting \(Format.percent(0.43))")
        #expect(shown.job.status == .completed)
        for compact in [false, true] {
            model.settings.compactRows = compact
            draw(NameCell(box: RowBox(shown), model: model))
        }

        // Asked again meanwhile, it is not started a second time.
        model.perform(.extract, on: [job.id])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await queue.extractionsAsked == [job.id])

        var done = job
        done.extraction = ExtractionResult(folder: "/nonexistent/macdm-tests/disc")
        await queue.tell(.done(done))
        await eventually { row(job)?.extracting == nil && model.extractions.isEmpty }
        #expect(await queue.extractionResults == [done.extraction])
        #expect(model.alert == nil)

        // It can be asked for again afterwards.
        model.perform(.extract, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id, job.id] }
    }

    /// Stopping removes what was unpacked so far, and only the owner may say that it goes.
    @Test func stopAsksBeforeAnythingIsRemoved() async {
        let job = archive()
        model.perform(.extract, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id] }
        await queue.tell(.stage(.extracting))
        await queue.tell(.fraction(0.2))
        await eventually { row(job)?.extracting == 0.2 }

        model.stopExtracting(job.id)

        // Asked, and nothing done yet.
        #expect(model.extractionToStop == job.id)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await queue.extractionsDiscarded.isEmpty)
        #expect(row(job)?.extracting == 0.2)
        draw(MainWindow(model: model))

        // "Keep Extracting": it goes on.
        model.extractionToStop = nil
        await queue.tell(.fraction(0.3))
        await eventually { row(job)?.extracting == 0.3 }

        // "Stop and Remove".
        model.stopExtracting(job.id)
        await model.confirmStopExtracting()

        #expect(await queue.extractionsDiscarded == [job.id])
        await eventually { row(job)?.extracting == nil && model.extractions.isEmpty }
        // The owner stopped it and knows: no alert, and nothing new is said about the archive.
        #expect(model.alert == nil && model.extractionToStop == nil)
        #expect(await queue.extractionResults.isEmpty)
    }

    @Test func stopIsOnlyForAnArchiveThatIsBeingExtracted() {
        let job = archive()
        model.stopExtracting(job.id)
        #expect(model.extractionToStop == nil)
    }

    /// "Extract To…": a set that does not fit on this disk goes to one where it does.
    @Test func extractToAsksForTheFolder() async {
        let job = archive()
        // Cancelled in the panel: nothing starts.
        model.perform(.extractTo, on: [job.id])
        await eventually { fixture.system.asked.count == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await queue.extractionsAsked.isEmpty)
        #expect(fixture.system.asked.first?.kind == .folder && fixture.system.asked.first?.directory == "/nonexistent/macdm-tests")

        let folder = URL(filePath: "/nonexistent/other-disk/games", directoryHint: .isDirectory)
        fixture.system.choices = [folder]
        model.perform(.extractTo, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id] }
        #expect(await queue.extractionFolders == [folder])
        await queue.tell(.failed(JobError(code: "cancelled", message: "Extracting was cancelled.")))
        await eventually { model.extractions.isEmpty }
    }

    @Test func aFailureIsSaidAndKept() async {
        let job = archive()
        model.perform(.extract, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id] }
        await queue.tell(.stage(.extracting))
        await queue.tell(.failed(JobError(code: "extractionFailed", message: "It is damaged.")))
        await eventually { row(job)?.extracting == nil && model.extractions.isEmpty }
        #expect(model.alert?.detail.hasPrefix("It is damaged.") == true)
        #expect(await queue.extractionResults == [ExtractionResult(problem: "It is damaged.")])
    }
}
