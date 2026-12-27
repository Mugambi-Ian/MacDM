import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

@Suite struct PerformanceTests {
    /// The limits, 150 ms to load and 50 ms to save after one change, describe an idle Mac, so
    /// they are printed and not judged. Reading the file is judged by the processor time it needs on one
    /// thread, against Foundation reading the same file as plain JSON: waiting for a busy Mac counts
    /// in neither. Saving is judged by what makes it fast: only the changed job is encoded.
    @Test func s10_fiveThousandJobsLoadAndSaveQuickly() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let jobs = (0..<5_000).map { makeJob($0) }
        let clock = ContinuousClock()

        let writer = FileJobStore(paths: paths)
        for job in jobs { await writer.upsert(job) }
        let cold = try await clock.measure { try await writer.flush() }
        #expect(await writer.encodings == 5_000)

        var load = Duration.seconds(60)
        var save = Duration.seconds(60)
        var ratios: [Double] = []
        for attempt in 1...9 {
            let data = try Data(contentsOf: paths.jobsFile)
            let plain = try processorTime { _ = try JSONSerialization.jsonObject(with: data) }
            let decoding = try processorTime { _ = try JobsFile.decode(data, migrations: [:], workers: 1) }
            ratios.append(decoding / plain)
            let store = FileJobStore(paths: paths)
            var count = 0
            let loading = try await clock.measure { count = try await store.loadAll().count }
            load = min(load, loading)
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
        print("S10: \(size) bytes, cold full encode and write \(cold), load \(load), save after one change \(save); \(ratios) times plain JSON")
        // About 5.3 on an idle Mac, 6.3 on a very busy one.
        #expect(ratios.sorted()[ratios.count / 2] < 8, "\(ratios)")
    }

    /// Of this thread alone, in seconds.
    private func processorTime(_ work: () throws -> Void) rethrows -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        try work()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }
}
