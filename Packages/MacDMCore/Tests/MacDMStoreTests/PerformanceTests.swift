import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

@Suite struct PerformanceTests {
    /// The best of up to twenty runs, since other tests and builds share the machine: it stops as soon
    /// as both limits are met. The cold encode of all the jobs is printed, not gated.
    @Test func s10_fiveThousandJobsLoadAndSaveQuickly() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let jobs = (0..<5_000).map { makeJob($0) }
        let clock = ContinuousClock()

        let writer = FileJobStore(paths: paths)
        for job in jobs { await writer.upsert(job) }
        let cold = try await clock.measure { try await writer.flush() }

        var load = Duration.seconds(60)
        var save = Duration.seconds(60)
        for attempt in 1...20 {
            if load < .milliseconds(150), save < .milliseconds(50) { break }
            if attempt > 1 { try await Task.sleep(for: .milliseconds(250)) }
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
        print("S10: \(size) bytes, cold full encode and write \(cold), load \(load), save after one change \(save)")
        // The limits describe an otherwise idle Mac. With several builds running at once the figures
        // say nothing about the store, so they are reported and not judged.
        var averages = [Double](repeating: 0, count: 3)
        getloadavg(&averages, 3)
        let busy = averages[0] > Double(ProcessInfo.processInfo.activeProcessorCount) * 2
        if busy, load >= .milliseconds(150) || save >= .milliseconds(50) {
            print("S10: not judged, load average \(averages[0]) on \(ProcessInfo.processInfo.activeProcessorCount) cores")
            return
        }
        #expect(load < .milliseconds(150))
        #expect(save < .milliseconds(50))
    }
}
