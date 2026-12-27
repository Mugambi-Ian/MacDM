import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

@Suite struct PerformanceTests {
    /// The limits, 150 ms to load and 50 ms to save after one change, describe an idle Mac. Here
    /// loading is counted in the time Foundation takes to read the same file as plain JSON, and saving
    /// in the time of the first full save, so that other tests and builds slow down both sides alike.
    /// The best of five of each.
    @Test func s10_fiveThousandJobsLoadAndSaveQuickly() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let jobs = (0..<5_000).map { makeJob($0) }
        let clock = ContinuousClock()

        let writer = FileJobStore(paths: paths)
        for job in jobs { await writer.upsert(job) }
        let cold = try await clock.measure { try await writer.flush() }

        var unit = Duration.seconds(60)
        var load = Duration.seconds(60)
        var save = Duration.seconds(60)
        for attempt in 1...5 {
            let data = try Data(contentsOf: paths.jobsFile)
            unit = min(unit, try clock.measure { _ = try JSONSerialization.jsonObject(with: data) })
            let store = FileJobStore(paths: paths)
            var count = 0
            load = min(load, try await clock.measure { count = try await store.loadAll().count })
            #expect(count == 5_000)

            var job = jobs[2_500]
            job.priority = attempt
            save = min(save, try await clock.measure {
                await store.upsert(job)
                try await store.flush()
            })
        }
        let size = try Data(contentsOf: paths.jobsFile).count
        print("S10: \(size) bytes, cold full encode and write \(cold), load \(load), save after one change \(save), plain JSON \(unit)")
        #expect(load / unit < 5, "\(load / unit)")
        // Encoding every job again would make this close to 1.
        #expect(save / cold < 0.34, "\(save / cold)")
    }
}
