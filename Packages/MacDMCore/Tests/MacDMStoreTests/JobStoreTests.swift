import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

@Suite struct JobStoreTests {
    @Test func s4_corruptJobsFileLoadsFromBackup() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let jobs = [makeJob(1), makeJob(2)]
        try writeJobs(jobs, to: paths.jobsBackupFile)
        try write("{\"jobs\":[{\"id\":", to: paths.jobsFile)

        let clock = ManualClock()
        let store = FileJobStore(paths: paths, clock: clock)
        #expect(try await store.loadAll() == jobs)
        #expect(await store.notice() == .recoveredFromBackup)
        #expect(names(in: paths.dataDirectory).contains { $0.hasPrefix("jobs.corrupt-") })

        try await store.flush()
        #expect(try readJobs(paths.jobsFile) == jobs)
    }

    @Test func missingJobsFileLoadsFromBackup() async throws {
        let temp = try TemporaryDirectory()
        try writeJobs([makeJob(1)], to: temp.paths.jobsBackupFile)
        let store = FileJobStore(paths: temp.paths)
        #expect(try await store.loadAll().count == 1)
        #expect(await store.notice() == .recoveredFromBackup)
    }

    @Test(arguments: [
        "not json", "", "{}", "{\"schemaVersion\":1}", "{\"jobs\":[{}],\"schemaVersion\":1}",
        "{\"jobs\":[,],\"schemaVersion\":1}", "{\"jobs\":[],\"schemaVersion\":\"1\"}",
    ])
    func s5_bothCorruptStartsEmptyAndKeepsTheFiles(broken: String) async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        try write(broken, to: paths.jobsFile)
        try write("also broken", to: paths.jobsBackupFile)

        let store = FileJobStore(paths: paths)
        #expect(try await store.loadAll().isEmpty)
        guard case .startedEmpty(let corrupt) = await store.notice() else {
            Issue.record("expected startedEmpty")
            return
        }
        #expect(corrupt.lastPathComponent.hasPrefix("jobs.corrupt-"))
        #expect(try Data(contentsOf: corrupt) == Data(broken.utf8))
        let kept = names(in: paths.dataDirectory).filter { $0.hasPrefix("jobs.corrupt-") }
        #expect(kept.count == 2)
    }

    @Test func s9_secretsNeverReachJobsFileAndGoWithTheJob() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let secrets = FileSecretStore(paths: paths)
        var job = makeJob()
        job.request.hasCookie = true
        job.request.hasAuthorization = true
        // Even a job that wrongly carries secrets must not put them on disk.
        job.request.headers = [HTTPHeader(name: "Cookie", value: "SECRET-header"),
                               HTTPHeader(name: "authorization", value: "SECRET-auth-header"),
                               HTTPHeader(name: "X-Plain", value: "kept")]
        job.sources = [Source(url: URL(string: "http://user:SECRET-password@127.0.0.1/a.zip")!)]
        job.request.referer = URL(string: "http://user:SECRET-referer@127.0.0.1/")

        try secrets.set("SECRET-cookie", for: .jobCookie(job.id))
        try secrets.set("Basic SECRET-basic", for: .jobAuthorization(job.id))
        try secrets.set("SECRET-pass", for: .jobPassword(job.id))
        #expect(try secrets.get(.jobCookie(job.id)) == "SECRET-cookie")
        #expect(try secrets.jobSecrets(job.id).authorization == "Basic SECRET-basic")

        let store = FileJobStore(paths: paths)
        await store.upsert(job)
        try await store.flush()
        let text = try String(contentsOf: paths.jobsFile, encoding: .utf8)
        #expect(!text.contains("SECRET"))
        #expect(text.contains("X-Plain"))

        await store.remove(job.id)
        try secrets.removeAll(forJob: job.id)
        try await store.flush()
        for key in SecretKey.all(forJob: job.id) { #expect(try secrets.get(key) == nil) }
        #expect(try readJobs(paths.jobsFile).isEmpty)
    }

    @Test func loadKeepsABackupAndNormalisesStatuses() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let statuses: [JobStatus] = [.running, .processing, .waiting, .paused, .completed, .failed, .queued]
        let jobs = statuses.enumerated().map { makeJob($0.offset, status: $0.element) }
        try writeJobs(jobs, to: paths.jobsFile)
        let original = try Data(contentsOf: paths.jobsFile)

        let store = FileJobStore(paths: paths)
        let loaded = try await store.loadAll()
        #expect(loaded.map(\.status) == [.queued, .queued, .queued, .paused, .completed, .failed, .queued])
        #expect(await store.notice() == nil)
        #expect(try Data(contentsOf: paths.jobsBackupFile) == original)
        try await store.flush()
        #expect(try readJobs(paths.jobsFile) == loaded)
    }

    @Test func writtenBytesMatchEncodingTheWholeDocument() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        var first = makeJob(1)
        first.name = "quote \" brace } bracket ] comma , backslash \\.zip"
        let jobs = [first, makeJob(2), makeJob(3)]
        let store = FileJobStore(paths: paths)
        for job in jobs { await store.upsert(job) }
        try await store.flush()
        #expect(try Data(contentsOf: paths.jobsFile) == MacDMJSON.encoder().encode(JobsDocument(jobs: jobs)))

        // Reload, so the bytes come from the file, then change one job.
        let reloaded = FileJobStore(paths: paths)
        #expect(try await reloaded.loadAll() == jobs)
        var changed = jobs[1]
        changed.priority = 9
        await reloaded.upsert(changed)
        try await reloaded.flush()
        let expected = [jobs[0], changed, jobs[2]]
        #expect(try Data(contentsOf: paths.jobsFile) == MacDMJSON.encoder().encode(JobsDocument(jobs: expected)))
    }

    @Test func manyJobsKeepTheirOrderAcrossParallelDecoding() async throws {
        let temp = try TemporaryDirectory()
        let jobs = (0..<1_003).map { makeJob($0) }
        try writeJobs(jobs, to: temp.paths.jobsFile)
        #expect(try await FileJobStore(paths: temp.paths).loadAll() == jobs)
    }

    @Test func damagedElementDeepInTheListIsCorrupt() async throws {
        let temp = try TemporaryDirectory()
        try writeJobs((0..<300).map { makeJob($0) }, to: temp.paths.jobsFile)
        var text = try String(contentsOf: temp.paths.jobsFile, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"queueIndex\":250", with: "\"queueIndex\":true")
        try write(text, to: temp.paths.jobsFile)
        let store = FileJobStore(paths: temp.paths)
        #expect(try await store.loadAll().isEmpty)
        #expect(await store.notice() != nil)
    }

    @Test func truncatedAndAlteredFilesNeverTrap() async throws {
        let whole = try MacDMJSON.encoder().encode(JobsDocument(jobs: [makeJob(1), makeJob(2)]))
        for length in 0..<whole.count {
            #expect(throws: (any Error).self) { try JobsFile.decode(whole.prefix(length), migrations: [:]) }
        }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            var bytes = whole
            let at = Int.random(in: 0..<bytes.count, using: &generator)
            bytes[at] = Array("{}[]\",:\\ 0x".utf8).randomElement(using: &generator)!
            _ = try? JobsFile.decode(bytes, migrations: [:])
        }
    }

    @Test func newerSchemaOpensReadOnly() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        try writeJobs([makeJob(1, status: .running)], version: 7, to: paths.jobsFile)
        let original = try Data(contentsOf: paths.jobsFile)

        let store = FileJobStore(paths: paths)
        #expect(try await store.loadAll().map(\.status) == [.queued])
        #expect(await store.notice() == .readOnlyNewerSchema(version: 7))
        await store.upsert(makeJob(2))
        try await store.flush()
        #expect(try Data(contentsOf: paths.jobsFile) == original)
        #expect(!exists(paths.jobsBackupFile))
    }

    @Test func olderSchemaRunsMigrations() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        try writeJobs([makeJob(1)], version: 0, to: paths.jobsFile)
        let rename: JobsFile.Migration = { document in
            guard case .array(var jobs)? = document["jobs"], case .object(var job) = jobs[0] else { return }
            job["name"] = .string("migrated.zip")
            jobs[0] = .object(job)
            document["jobs"] = .array(jobs)
        }
        let store = FileJobStore(paths: paths, clock: ContinuousClock(), migrations: [0: rename])
        #expect(try await store.loadAll().map(\.name) == ["migrated.zip"])
        try await store.flush()
        let written = try MacDMJSON.decoder().decode(JobsDocument.self, from: Data(contentsOf: paths.jobsFile))
        #expect(written.schemaVersion == 1)
        #expect(written.jobs.map(\.name) == ["migrated.zip"])
    }

    @Test func changesAreWrittenOneSecondAfterTheFirstOne() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let clock = ManualClock()
        let store = FileJobStore(paths: paths, clock: clock)
        await store.upsert(makeJob(1))
        try await sleepers(clock, 1)
        await clock.advance(by: .milliseconds(900))
        await store.upsert(makeJob(2))
        #expect(!exists(paths.jobsFile))
        #expect(clock.sleeperCount == 1)
        await clock.advance(by: .milliseconds(100))
        try await eventually { exists(paths.jobsFile) }
        #expect(try readJobs(paths.jobsFile).count == 2)
    }

    @Test func changeBeforeLoadKeepsTheExistingList() async throws {
        let temp = try TemporaryDirectory()
        try writeJobs([makeJob(1)], to: temp.paths.jobsFile)
        let store = FileJobStore(paths: temp.paths)
        await store.upsert(makeJob(2))
        try await store.flush()
        #expect(try readJobs(temp.paths.jobsFile).count == 2)
    }

    @Test func unreadableFileIsNeverOverwritten() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        // A directory where the file should be: it exists but cannot be read.
        try FileManager.default.createDirectory(at: paths.jobsFile, withIntermediateDirectories: true)
        let store = FileJobStore(paths: paths)
        await #expect(throws: (any Error).self) { try await store.loadAll() }
        await store.upsert(makeJob())
        await #expect(throws: (any Error).self) { try await store.flush() }
        #expect(names(in: paths.dataDirectory) == ["jobs.json"])
    }

    @Test func dataDirectoryAndFilesArePrivate() async throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let store = FileJobStore(paths: paths)
        await store.upsert(makeJob())
        try await store.flush()
        #expect(try mode(paths.dataDirectory) == 0o700)
        #expect(try mode(paths.jobsFile) == 0o600)
    }

    @Test func atomicWriteReplacesAndLeavesNoTemporary() throws {
        let temp = try TemporaryDirectory()
        let file = temp.url.appending(path: "value")
        try AtomicFile.write(Data("one".utf8), to: file)
        try AtomicFile.write(Data("two".utf8), to: file, permissions: 0o600)
        #expect(try Data(contentsOf: file) == Data("two".utf8))
        #expect(try mode(file) == 0o600)
        #expect(names(in: temp.url) == ["value"])
        #expect(throws: (any Error).self) {
            try AtomicFile.write(Data(), to: temp.url.appending(path: "missing/value"))
        }
    }
}
