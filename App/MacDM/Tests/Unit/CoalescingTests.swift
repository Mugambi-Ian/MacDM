import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct CoalescingTests {
    private func progress(_ job: Job, _ received: Int64) -> QueueEvent {
        .progress(JobProgress(jobID: job.id, received: received, total: 1_000, bytesPerSecond: Double(received)))
    }

    /// As the queue sends it: the progress, then a summary that counts it.
    private func show(_ model: AppModel, _ job: Job, _ received: Int64) {
        model.handle(progress(job, received))
        model.handle(.summary(QueueSummary(running: 1, totalBytesPerSecond: Double(received))))
    }

    @Test func rowsAndStatusBarChangeTogether() {
        let fixture = Fixture()
        let job = fixture.job("a.mp4", .running)
        fixture.show([job])
        let row = { fixture.model.boxes[job.id]?.row }
        show(fixture.model, job, 0)
        // The next one comes at once, well within 250 ms.
        fixture.model.handle(progress(job, 700))
        #expect(row()?.speed == 0 && fixture.model.summary.totalBytesPerSecond == 0)
        fixture.model.handle(.summary(QueueSummary(running: 1, totalBytesPerSecond: 700)))
        #expect(row()?.speed == 700 && row()?.received == 700 && fixture.model.summary.totalBytesPerSecond == 700)
    }

    @Test func appliesOneUpdatePerJobPer250Milliseconds() {
        let fixture = Fixture()
        let job = fixture.job("a.mp4", .running)
        fixture.show([job])
        let box = fixture.model.boxes[job.id]!
        show(fixture.model, job, 100)
        #expect(box.row.received == 100)
        fixture.time.advance(.milliseconds(100))
        fixture.model.handle(progress(job, 200))
        fixture.model.handle(progress(job, 300))
        #expect(box.row.received == 100)
        fixture.model.flushPending()
        #expect(box.row.received == 100)
        fixture.time.advance(.milliseconds(150))
        fixture.model.flushPending()
        #expect(box.row.received == 300, "the latest update wins")
    }

    @Test func jobsAreThrottledIndependentlyAndTicksDoNotRebuildTheList() {
        let fixture = Fixture()
        let one = fixture.job("a.mp4", .running, index: 1)
        let two = fixture.job("b.mp4", .running, index: 2)
        fixture.show([one, two])
        let before = fixture.model.visible.map(ObjectIdentifier.init)
        fixture.model.handle(progress(one, 100))
        fixture.model.handle(progress(two, 500))
        fixture.model.handle(.summary(QueueSummary(running: 2)))
        #expect(fixture.model.boxes[two.id]?.row.received == 500)
        #expect(fixture.model.visible.map(ObjectIdentifier.init) == before)
    }

    @Test func stoppingDropsProgressSoSpeedIsBlank() {
        let fixture = Fixture()
        var job = fixture.job("a.mp4", .running)
        fixture.show([job])
        show(fixture.model, job, 100)
        #expect(fixture.model.boxes[job.id]?.row.speed == 100)
        job.status = .paused
        job.receivedBytes = 100
        fixture.show([job])
        #expect(fixture.model.boxes[job.id]?.row.speed == nil)
        #expect(fixture.model.boxes[job.id]?.row.received == 100)
    }

    @Test func speedHistoryKeepsOneSampleASecondForAMinute() {
        let fixture = Fixture()
        let job = fixture.job("a.mp4", .running)
        fixture.show([job])
        for tick in 0..<300 {
            show(fixture.model, job, Int64(tick))
            fixture.time.advance(.milliseconds(250))
        }
        #expect(fixture.model.speedHistory[job.id]?.count == 60)
    }
}
