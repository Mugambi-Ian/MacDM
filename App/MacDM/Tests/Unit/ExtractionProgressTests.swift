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

        // First the archive is read through: a bar that only moves until the tool says how far it is.
        await queue.tell(.stage(.checkingArchive))
        await eventually { row(job)?.isChecking == true }
        // What the last attempt said is taken from the download itself, not only hidden in the row.
        await eventually { await queue.extractionsBegun == [job.id] }
        #expect(await queue.extractionFolders == [nil])
        var shown = try #require(row(job))
        #expect(shown.isExtracting && shown.statusNote == "Verifying (1/2)")
        #expect(shown.shownTimeLeftText == Format.timeLeft(nil))
        #expect(shown.unpacking?.fraction == nil && shown.shownSpeed == nil && shown.shownTimeLeft == nil)
        // What went wrong last time is not shown beside the new attempt.
        #expect(!shown.hasExtractionProblem && !shown.wasNotExtracted)
        draw(ProgressCell(box: RowBox(shown)))
        // Then it is measured, with a time left. Nothing is written, so there is no speed.
        await queue.tell(.stage(.checkingArchive))
        try await Task.sleep(for: .milliseconds(30))
        await queue.tell(.fraction(0.9))
        await eventually { row(job)?.unpacking?.fraction == 0.9 }
        shown = try #require(row(job))
        #expect(shown.isChecking && shown.shownTimeLeft != nil && shown.shownSpeed == nil)
        // The time is that of this step alone, and says so.
        #expect(shown.shownTimeLeftText.hasSuffix(" (1/2)"))
        draw(ProgressCell(box: RowBox(shown)))

        // Then it is unpacked: a bar of its own, from nothing.
        await queue.tell(.stage(.extracting))
        await queue.tell(.size(2_000_000_000))
        await eventually { row(job)?.unpacking?.fraction == 0 }
        shown = try #require(row(job))
        #expect(!shown.isChecking && shown.statusNote == "Extracting (2/2)" && shown.extractionStepTitle == "Extracting (2/2)")
        // Nothing of the checking is carried over.
        #expect(shown.shownTimeLeft == nil)
        // Asked once to forget the old problem, not at every stage.
        #expect(await queue.extractionsBegun == [job.id])

        try await Task.sleep(for: .milliseconds(30))
        await queue.tell(.fraction(0.437))
        await eventually { row(job)?.unpacking?.fraction == 0.43 }
        shown = try #require(row(job))
        // As a download has them.
        #expect((shown.shownSpeed ?? 0) > 0 && shown.shownTimeLeft != nil)
        #expect(shown.shownTimeLeftText.hasSuffix(" (2/2)"))
        // The window's totals are of downloads.
        #expect(shown.speed == nil && shown.timeLeft == nil)
        #expect(shown.job.status == .completed)
        for compact in [false, true] {
            model.settings.compactRows = compact
            draw(NameCell(box: RowBox(shown), model: model))
        }
        draw(ProgressCell(box: RowBox(shown)))

        // Asked again meanwhile, it is not started a second time.
        model.perform(.extract, on: [job.id])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await queue.extractionsAsked == [job.id])

        var done = job
        done.extraction = ExtractionResult(folder: "/nonexistent/macdm-tests/disc")
        await queue.tell(.done(done))
        await eventually { row(job)?.unpacking == nil && model.extractions.isEmpty }
        #expect(await queue.extractionResults == [done.extraction])
        #expect(model.alert == nil)

        // It can be asked for again afterwards.
        model.perform(.extract, on: [job.id])
    }

    /// The speed is that of the last steps, and the time left what is left at that speed.
    @Test func unpackingHasASpeedAndAnEndAsADownloadHas() {
        let start = ContinuousClock.now
        var unpacking = Unpacking()
        // The checking is measured by itself: a time left, and no speed, for nothing is written.
        unpacking.check(at: start - .seconds(100))
        #expect(unpacking.isChecking && unpacking.fraction == nil)
        var changed = unpacking.reach(0.5, at: start - .seconds(50))
        #expect(changed && unpacking.timeLeft == .seconds(50) && unpacking.bytesPerSecond == nil)
        // Nothing of it counts for the unpacking.
        unpacking.begin(at: start)
        unpacking.bytes = 1_000_000_000
        #expect(!unpacking.isChecking && unpacking.fraction == 0 && unpacking.bytesPerSecond == nil && unpacking.timeLeft == nil)

        changed = unpacking.reach(0.101, at: start + .seconds(10))
        #expect(changed)
        #expect(unpacking.fraction == 0.1)
        #expect(abs((unpacking.bytesPerSecond ?? 0) - 10_000_000) < 1)
        #expect(unpacking.timeLeft == .seconds(90))
        // Less than a percent more is not shown.
        changed = unpacking.reach(0.105, at: start + .seconds(11))
        #expect(!changed)

        // It slows down: after enough steps the first, fast ones no longer count.
        for step in 1...12 { _ = unpacking.reach(0.1 + Double(step) / 100, at: start + .seconds(10 + step * 10)) }
        #expect(abs((unpacking.bytesPerSecond ?? 0) - 1_000_000) < 1)
        #expect(unpacking.timeLeft == .seconds(780))

        // Without a size there is still an end.
        var unsized = Unpacking()
        unsized.begin(at: start)
        _ = unsized.reach(0.5, at: start + .seconds(30))
        #expect(unsized.bytesPerSecond == nil && unsized.timeLeft == .seconds(30))
        changed = unsized.reach(1, at: start + .seconds(60))
        #expect(changed && unsized.timeLeft == .seconds(0))
    }

    /// Stopping removes what was unpacked so far, and only the owner may say that it goes.
    @Test func stopAsksBeforeAnythingIsRemoved() async {
        let job = archive()
        model.perform(.extract, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id] }
        await queue.tell(.stage(.checkingArchive))
        await queue.tell(.stage(.extracting))
        await queue.tell(.fraction(0.2))
        await eventually { row(job)?.unpacking?.fraction == 0.2 }

        model.stopExtracting(job.id)

        // Asked, and nothing done yet.
        #expect(model.extractionToStop == job.id)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await queue.extractionsDiscarded.isEmpty)
        #expect(row(job)?.unpacking?.fraction == 0.2)
        draw(MainWindow(model: model))

        // "Keep Extracting": it goes on.
        model.extractionToStop = nil
        await queue.tell(.fraction(0.3))
        await eventually { row(job)?.unpacking?.fraction == 0.3 }

        // "Stop and Remove". The question closes first, as it does on screen, and what it was
        // about is forgotten with it: the button still knows.
        model.stopExtracting(job.id)
        model.extractionToStop = nil
        await model.confirmStopExtracting(job.id)

        #expect(await queue.extractionsDiscarded == [job.id])
        await eventually { row(job)?.unpacking == nil && model.extractions.isEmpty }
        // The owner stopped it and knows: no alert, and nothing new is said about the archive.
        #expect(model.alert == nil && model.extractionToStop == nil)
        #expect(await queue.extractionResults.isEmpty)
    }

    @Test func stopIsOnlyForAnArchiveThatIsBeingExtracted() async {
        let job = archive()
        model.stopExtracting(job.id)
        #expect(model.extractionToStop == nil)
        await model.confirmStopExtracting(job.id)
        #expect(await queue.extractionsDiscarded.isEmpty)
    }

    /// While the archive is still being checked there is as much to stop.
    @Test func stopWorksWhileTheArchiveIsChecked() async {
        let job = archive()
        model.perform(.extract, on: [job.id])
        await eventually { await queue.extractionsAsked == [job.id] }
        await queue.tell(.stage(.checkingArchive))
        await eventually { row(job)?.isChecking == true }
        model.stopExtracting(job.id)
        #expect(model.extractionToStop == job.id)
        model.extractionToStop = nil
        await model.confirmStopExtracting(job.id)
        #expect(await queue.extractionsDiscarded == [job.id])
        await eventually { row(job)?.unpacking == nil && model.extractions.isEmpty }
        #expect(model.alert == nil)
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
        await eventually { row(job)?.unpacking == nil && model.extractions.isEmpty }
        #expect(model.alert?.detail.hasPrefix("It is damaged.") == true)
        #expect(await queue.extractionResults == [ExtractionResult(problem: "It is damaged.")])
    }
}
