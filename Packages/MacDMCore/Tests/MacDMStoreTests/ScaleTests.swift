import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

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

/// "Remove Completed" on a long list.
@Test func removingAJobDoesNotDependOnTheLengthOfTheList() async throws {
    let ratio = try await growth(from: 200, to: 3_200, limit: 5) { count in
        let temp = try TemporaryDirectory()
        let store = FileJobStore(paths: temp.paths, clock: ManualClock())
        let jobs = (0..<count).map { makeJob($0) }
        for job in jobs { await store.upsert(job) }
        let time = await ContinuousClock().measure { for job in jobs.prefix(100) { await store.remove(job.id) } }
        #expect(try await store.loadAll().map(\.id) == jobs.dropFirst(100).map(\.id))
        return time
    }
    #expect(ratio < 5, "16 times the list took \(ratio) times as long")
}

@Test func removedJobsStayRemovedAndTheOrderIsKept() async throws {
    let temp = try TemporaryDirectory()
    let store = FileJobStore(paths: temp.paths, clock: ManualClock())
    var jobs = (0..<6).map { makeJob($0) }
    for job in jobs { await store.upsert(job) }
    await store.remove(jobs[1].id)
    await store.remove(jobs[1].id)
    await store.remove(jobs[4].id)
    jobs[5].priority = 9
    await store.upsert(jobs[5])
    // Undo puts it at the end.
    await store.upsert(jobs[1])
    let expected = [jobs[0], jobs[2], jobs[3], jobs[5], jobs[1]]
    #expect(try await store.loadAll() == expected)
    try await store.flush()
    await store.remove(jobs[0].id)
    try await store.flush()
    #expect(try await FileJobStore(paths: temp.paths).loadAll().map(\.id) == expected.dropFirst().map(\.id))
}
