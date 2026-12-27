import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct SampleQueueTests {
    private func draft(_ name: String) -> JobDraft {
        JobDraft(url: URL(string: "https://a.example.com/\(name)")!, origin: .manual, expectedSize: 4_000_000)
    }

    @Test func runsUpToTheLimitAndFinishes() async {
        let fixture = Fixture(maxRunning: 2)
        try? await fixture.queue.start()
        await fixture.queue.add([draft("1"), draft("2"), draft("3")])
        #expect(await fixture.queue.allJobs().map(\.status) == [.running, .running, .queued])
        for _ in 0..<200 { await fixture.queue.tick(.seconds(1)) }
        #expect(await fixture.queue.allJobs().allSatisfy { $0.status == .completed })
    }

    @Test func pauseKeepsProgressAndStartNowIgnoresTheLimit() async {
        let fixture = Fixture(maxRunning: 1)
        try? await fixture.queue.start()
        let ids = await fixture.queue.add([draft("1"), draft("2")])
        await fixture.queue.tick(.milliseconds(250))
        await fixture.queue.startNow([ids[1]])
        #expect(await fixture.queue.allJobs().map(\.status) == [.running, .running])
        await fixture.queue.pause([ids[0]])
        let first = await fixture.queue.allJobs()[0]
        #expect(first.status == .paused)
        #expect(first.receivedBytes > 0)
    }

    @Test func eventStreamDrivesTheModel() async {
        let fixture = Fixture()
        await fixture.model.start()
        await fixture.queue.add([draft("a.mp4")])
        await fixture.eventually { fixture.model.visible.count == 1 && fixture.model.summary.running == 1 }
        await fixture.queue.tick(.seconds(1))
        fixture.time.advance(.seconds(1))
        await fixture.eventually { (fixture.model.visible.first?.row.received ?? 0) > 0 }
        fixture.model.pauseAll()
        await fixture.eventually { fixture.model.badges[.active] == 0 }
    }
}
