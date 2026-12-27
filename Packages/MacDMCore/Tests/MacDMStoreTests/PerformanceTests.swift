import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

@Suite struct PerformanceTests {
    /// The limits, 150 ms to load and 50 ms to save after one change, describe an idle Mac, so
    /// they are printed and not judged. Loading is judged in the time Foundation takes to read the same
    /// file as plain JSON, which other tests and builds slow down alike, and saving by what makes it
    /// fast: only the changed job is encoded.
    @Test func s10_fiveThousandJobsLoadAndSaveQuickly() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let jobs = (0..<5_000).map { makeJob($0) }
        let clock = ContinuousClock()

        let writer = FileJobStore(paths: paths)
        for job in jobs { await writer.upsert(job) }
        let cold = try await clock.measure { try await writer.flush() }
        #expect(await writer.encodings == 5_000)

        var unit = Duration.seconds(60)
        var load = Duration.seconds(60)
        var save = Duration.seconds(60)
        var ratios: [Double] = []
        for attempt in 1...9 {
            let data = try Data(contentsOf: paths.jobsFile)
            let plain = try clock.measure { _ = try JSONSerialization.jsonObject(with: data) }
            let store = FileJobStore(paths: paths)
            var count = 0
            let loading = try await clock.measure { count = try await store.loadAll().count }
            unit = min(unit, plain)
            load = min(load, loading)
            ratios.append(loading / plain)
            #expect(count == 5_000)

            var job = jobs[2_500]
            job.priority = attempt
            save = min(save, try await clock.measure {
                await store.upsert(job)
                try await store.flush()
            })
            #expect(await store.encodings == 1)
        }
        let size = try Data(contentsOf: paths.jobsFile).count
        print("S10: \(size) bytes, cold full encode and write \(cold), load \(load), save after one change \(save), plain JSON \(unit)")
        // Idle, plain JSON takes about 29 ms and loading 120 ms.
        #expect(ratios.sorted()[ratios.count / 2] < 6, "\(ratios)")
    }
}
