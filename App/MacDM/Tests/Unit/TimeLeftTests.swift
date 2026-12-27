import Foundation
import MacDMModels
import Testing
@testable import MacDM

/// The time left for several downloads together (spec/05 section 11).
@MainActor
struct TimeLeftTests {
    private let fixture = Fixture()

    private func row(_ status: JobStatus, total: Int64?, received: Int64 = 0, speed: Double = 0) -> JobRow {
        var job = fixture.job("a.bin", status, total: total)
        job.receivedBytes = received
        let progress = status == .running
            ? JobProgress(jobID: job.id, received: received, total: total, bytesPerSecond: speed) : nil
        return JobRow(job: job, progress: progress)
    }

    @Test func whatIsLeftOfAllOverTheSpeedOfAll() {
        let rows = [row(.running, total: 1_000, received: 400, speed: 100), row(.running, total: 3_000, received: 0, speed: 200)]
        // 600 and 3,000 are left, at 300 a second.
        #expect(rows.timeLeftTogether == .seconds(12))
        // One alone is as its own row says, rounded up.
        #expect([row(.running, total: 1_000, received: 0, speed: 300)].timeLeftTogether == .seconds(4))
    }

    @Test func whatIsQueuedIsStillToCome() {
        let running = row(.running, total: 1_000, received: 400, speed: 100)
        #expect([running, row(.queued, total: 400, received: 100)].timeLeftTogether == .seconds(9))
        // Its size is not known before it starts.
        #expect([running, row(.queued, total: nil)].timeLeftTogether == .seconds(6))
    }

    @Test func whatDoesNotGoOnByItselfDoesNotCount() {
        let running = row(.running, total: 1_000, received: 400, speed: 100)
        let others = [JobStatus.paused, .waiting, .failed, .completed, .processing].map { row($0, total: 50_000, received: 10) }
        #expect(([running] + others).timeLeftTogether == .seconds(6))
    }

    @Test func nothingIsSaidWhereNothingIsKnown() {
        #expect([JobRow]().timeLeftTogether == nil)
        #expect([row(.queued, total: 400), row(.paused, total: 400)].timeLeftTogether == nil)
        #expect([row(.running, total: 1_000, received: 400, speed: 0)].timeLeftTogether == nil)
        #expect([row(.running, total: nil, received: 400, speed: 100), row(.running, total: 1_000, speed: 100)].timeLeftTogether == nil)
        #expect([row(.running, total: 1_000, received: 1_000, speed: 100)].timeLeftTogether == nil)
        // A line that all but stands still.
        #expect([row(.running, total: 1 << 50, speed: 1)].timeLeftTogether == nil)
    }

    @Test func theFoldersAndTheStatusBarSayIt() {
        var first = fixture.job("a.mp4", .running, index: 1, total: 1_000)
        first.destinationDirectory = "/nonexistent/macdm-tests/Video"
        var second = fixture.job("b.mp4", .paused, index: 2, total: 500)
        second.destinationDirectory = "/nonexistent/macdm-tests/Video"
        let third = fixture.job("c.zip", .queued, index: 3, total: 200)
        fixture.show([first, second, third])
        let model = fixture.model
        model.listStyle = .tree
        #expect(model.timeLeft == nil && model.tree[0].timeLeft == nil)

        model.handle(.progress(JobProgress(jobID: first.id, received: 400, total: 1_000, bytesPerSecond: 100)))
        let summary = QueueSummary(running: 1, queued: 1, totalBytesPerSecond: 100)
        model.handle(.summary(summary))
        // All: 600 of the first and the 200 that are queued. The folder: the first alone.
        #expect(model.timeLeft == .seconds(8) && model.tree[0].timeLeft == .seconds(8))
        #expect(model.tree[0].folders[0].timeLeft == .seconds(6))
        #expect(StatusBar.activity(summary, timeLeft: model.timeLeft) == "1 active — 100 bytes/s — \(Format.timeLeft(.seconds(8))) left")
        #expect(StatusBar.activity(summary) == "1 active — 100 bytes/s")
        #expect(StatusBar.activity(QueueSummary(), timeLeft: .seconds(8)) == "No active downloads")
    }
}
