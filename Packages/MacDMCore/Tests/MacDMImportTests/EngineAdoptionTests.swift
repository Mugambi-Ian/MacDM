import Foundation
import MacDMEngine
@testable import MacDMImport
import MacDMModels
import MacDMTestSupport
import Testing

/// These cases run the real `DownloadEngine`. `MACDM_TEST_REAL_ENGINE=0` leaves them out.
let realEngineIsAvailable = ProcessInfo.processInfo.environment["MACDM_TEST_REAL_ENGINE"] != "0"

extension Trait where Self == ConditionTrait {
    static var needsRealEngine: Self { .enabled(if: realEngineIsAvailable, "switched off by MACDM_TEST_REAL_ENGINE=0") }
}

private let mebibyte = HyperDMFixture.mebibyte

/// Imports `item`, resumes it with the real engine, and returns the last event.
private func resume(_ item: HyperDMFixture.Download, in harness: ImportHarness) async throws -> JobEvent? {
    let state = try await harness.checkAdopted(item)
    let job = try #require(await harness.inserter.jobs.first)
    let factory = SessionFactory { configuration, delegate, queue in
        LoopbackGuard.install(in: configuration)
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }
    let engine = DownloadEngine(environment: EngineEnvironment(
        resumeStore: harness.resume, secrets: harness.secrets, hostProfiles: MemoryHostProfileStore(),
        settings: { EngineSettings() }, sessionFactory: factory))
    var last: JobEvent?
    for await event in await engine.start(JobRequest(job: job), resume: state) { last = event }
    return last
}

/// Distinct body bytes asked for, without the one-byte probes. A range asked for twice (a retry on
/// a busy machine, or a re-split near the end) counts once, so the figure does not depend on timing.
private func fetchedBytes(_ server: RangeServer) throws -> Int64 {
    let ranges = try server.requests().filter { $0.range != "bytes=0-0" && $0.status == 206 }
        .compactMap { request -> (first: Int64, last: Int64)? in
            guard let first = request.first, let last = request.last, last >= first else { return nil }
            return (first, last)
        }
        .sorted { $0.first < $1.first }
    var total: Int64 = 0
    var covered: Int64 = -1
    for range in ranges where range.last > covered {
        total += range.last - max(range.first, covered + 1) + 1
        covered = range.last
    }
    return total
}

private func adoptable(_ server: RangeServer, etag: String = "v1", metaETag: String = "v1", dataMissing: Int64 = 0) -> HyperDMFixture.Download {
    let size = 48 * mebibyte
    var item = HyperDMFixture.Download(name: "e.bin", url: server.url("e.bin", size: size, seed: 3, ["etag": etag]).absoluteString,
                                       size: size, seed: 3,
                                       segments: HyperDMFixture.segments(total: size, count: 2, progress: 12 * mebibyte))
    item.etag = "\"\(metaETag)\""
    item.dataEnd = { $0.cursor - dataMissing }
    // One connection per segment, so that no range is split or asked for twice and bytes can be counted.
    item.fields = ["follows_default": .bool(false), "connections": .int(2)]
    return item
}

@Test(.needsRealEngine) func I8_adoptedDownloadCompletes() async throws { try await completeAdopted(dataMissing: 0) }

@Test(.needsRealEngine) func I9_missingDataIsFetchedAgain() async throws {
    try await completeAdopted(dataMissing: 8 * mebibyte + 30_000)
}

private func completeAdopted(dataMissing: Int64) async throws {
    let server = try await RangeServer.start()
    defer { server.stop() }
    let fixture = try HyperDMFixture()
    let item = adoptable(server, dataMissing: dataMissing)
    try fixture.write([item])
    let before = try fixture.fingerprints()
    let harness = ImportHarness(fixture)
    let entry = try #require(try await harness.run().entry(item.id))
    let adopted = try #require(entry.adoptedBytes)

    guard case .finished(let finished) = try await resume(item, in: harness) else { Issue.record("did not finish"); return }
    #expect(finished.bytes == item.size)
    #expect(try HyperDMFixture.sha256(finished.partPath) == RangeContent(seed: 3, size: item.size).sha256)
    // `adopted` is already net of the rewind, so at least the rest is asked for, and the adopted
    // part is not asked for again.
    let fetched = try fetchedBytes(server)
    #expect(fetched >= item.size - adopted)
    #expect(fetched < item.size)
    #expect(try fixture.fingerprints() == before)
}

@Test func theReportNamesTheHyperDMVersion() async throws {
    let fixture = try HyperDMFixture()
    try fixture.write([])
    let inserter = RecordingInserter([])
    let importer = HyperDMImporter(environment: ImportEnvironment(
        paths: fixture.paths, existingJobs: { [] }, inserter: inserter, resumeStore: MemoryResumeStore(),
        secrets: MemorySecretStore(), settings: MemorySettingsStore(), isHyperDMRunning: { false }, hyperDMVersion: { "0.10.9" }))
    var report: ImportReport?
    for await event in await importer.commit(try await importer.makePlan(), options: ImportOptions()) {
        if case .finished(let value) = event { report = value }
    }
    #expect(report?.hyperdmVersion == "0.10.9")
}

@Test(.needsRealEngine) func I10_changedETagFailsTheJob() async throws {
    let server = try await RangeServer.start()
    defer { server.stop() }
    let fixture = try HyperDMFixture()
    let item = adoptable(server, etag: "new", metaETag: "old")
    try fixture.write([item])
    let before = try fixture.fingerprints()
    let harness = ImportHarness(fixture)
    try await harness.run()
    guard case .failed(let error, _) = try await resume(item, in: harness) else { Issue.record("did not fail"); return }
    #expect(error == .resourceChanged)
    #expect(try fixture.fingerprints() == before)
}
