import Foundation
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import Testing

/// How much longer `work` takes on a list `large / small` times as long: the best of five of each,
/// taken in turn. Other work can only make a time longer, so a figure over `limit` is not believed
/// until many more rounds have confirmed it.
private func growth(from small: Int, to large: Int, limit: Double, _ work: (Int) async throws -> Duration) async rethrows -> Double {
    var best = (small: Duration.seconds(600), large: Duration.seconds(600))
    for round in 1...40 {
        best.small = min(best.small, try await work(small))
        best.large = min(best.large, try await work(large))
        if round >= 5, best.large / best.small < limit { break }
    }
    return best.large / best.small
}

/// The store of the other tests searches its list for every change.
private struct Shelf: JobStoring {
    var jobs: [Job] = []
    func loadAll() async throws -> [Job] { jobs }
    func upsert(_ job: Job) async {}
    func remove(_ id: Job.ID) async {}
    func flush() async throws {}
}

private func queue(_ jobs: [Job] = []) async throws -> QueueController {
    let queue = QueueController(engine: FakeEngine(), media: FakeMedia(), post: FakePost(), jobs: Shelf(jobs: jobs), resume: MemoryResumeStore(),
                                secrets: MemorySecretStore(), settings: MemorySettingsStore(), system: UnrestrictedConditions(), clock: ManualClock())
    try await queue.start()
    return queue
}

private func finished(_ count: Int, _ suffix: String) -> [Job] {
    (0..<count).map { index in
        var job = Job(name: "old\(index).\(suffix)", sources: [Source(url: link("old\(index).\(suffix)"))],
                      destinationDirectory: "/nowhere/downloads", queueIndex: index)
        job.status = .completed
        return job
    }
}

/// Every `.zip` may be the last volume of a set, so its siblings are looked at.
@Test func manyZipFilesInOneFolderAreNotComparedWithEachOther() async throws {
    let ratio = try await growth(from: 200, to: 1_600, limit: 20) { count in
        let queue = try await queue()
        let jobs = finished(count, "zip")
        return await ContinuousClock().measure { await queue.insert(jobs) }
    }
    #expect(ratio < 20, "8 times the list took \(ratio) times as long")
}

/// A pasted list of links.
@Test func addingManyLinksToALongListIsQuick() async throws {
    let ratio = try await growth(from: 100, to: 3_200, limit: 6) { count in
        let queue = try await queue(finished(count, "bin"))
        let drafts = (0..<600).map { index in
            var draft = draft("new\(index).bin")
            draft.startPaused = true
            return draft
        }
        return await ContinuousClock().measure { #expect(await queue.add(drafts).count == 600) }
    }
    #expect(ratio < 6, "32 times the list took \(ratio) times as long")
}
