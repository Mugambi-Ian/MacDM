import Foundation
@testable import MacDMImport
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

/// Stands in for the queue.
actor RecordingInserter: JobInserting {
    private(set) var jobs: [Job] = []
    init(_ jobs: [Job] = []) { self.jobs = jobs }
    func insert(_ jobs: [Job]) async {
        let known = Set(self.jobs.map(\.id))
        self.jobs += jobs.filter { !known.contains($0.id) }
    }
}

struct TestFailure: Error {
    var description: String
}

final class Flag: Sendable {
    private let state: Mutex<Bool>
    init(_ value: Bool) { state = Mutex(value) }
    var value: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// An importer over in-memory stores and a fixture's folders.
struct ImportHarness {
    let fixture: HyperDMFixture
    let inserter: RecordingInserter
    let resume = MemoryResumeStore()
    let secrets = MemorySecretStore()
    let settings = MemorySettingsStore()
    let isRunning: Flag
    let importer: HyperDMImporter

    init(_ fixture: HyperDMFixture, existing: [Job] = [], secrets override: (any SecretStoring)? = nil,
         settings settingsOverride: (any SettingsStoring)? = nil, isRunning: Flag = Flag(false), hooks change: (inout ImportHooks) -> Void = { _ in }) {
        self.fixture = fixture
        let inserter = RecordingInserter(existing)
        self.isRunning = isRunning
        self.inserter = inserter
        var hooks = ImportHooks()
        hooks.sleep = { _ in }
        // The store module's atomic writer is another work package's.
        hooks.writeFile = { data, file, permissions in
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: Int(permissions)], ofItemAtPath: HyperDMFixture.path(file))
        }
        change(&hooks)
        importer = HyperDMImporter(
            environment: ImportEnvironment(paths: fixture.paths, existingJobs: { await inserter.jobs }, inserter: inserter,
                                           resumeStore: resume, secrets: override ?? secrets,
                                           settings: settingsOverride ?? settings,
                                           isHyperDMRunning: { isRunning.value }),
            hooks: hooks)
    }

    @discardableResult
    func commit(_ plan: ImportPlan, _ options: ImportOptions = ImportOptions()) async throws -> (report: ImportReport, events: [ImportEvent]) {
        var events: [ImportEvent] = []
        for await event in await importer.commit(plan, options: options) { events.append(event) }
        guard case .finished(let report) = events.last else { throw TestFailure(description: "import did not finish") }
        return (report, events)
    }

    @discardableResult
    func run(_ options: ImportOptions = ImportOptions()) async throws -> ImportReport {
        try await commit(await importer.makePlan(), options).report
    }

    /// Files in the destination that are not HyperDM's.
    var ownFiles: [String] {
        get throws {
            try FileManager.default.contentsOfDirectory(atPath: fixture.destinationPath)
                .filter { !$0.hasSuffix(".part") && !$0.hasSuffix(".meta") }.sorted()
        }
    }

    /// The adoption output is right whatever engine continues it: valid segments, a full-size part
    /// file, and server content below every cursor.
    func checkAdopted(_ download: HyperDMFixture.Download, sourceLocation: SourceLocation = #_sourceLocation) async throws -> ResumeState {
        let state = try #require(try resume.load(download.id), sourceLocation: sourceLocation)
        let job = try #require(await inserter.jobs.first { $0.id == download.id }, sourceLocation: sourceLocation)
        try Segment.validate(state.segments, total: state.total)
        #expect(state.total == download.size, sourceLocation: sourceLocation)
        #expect(job.origin == .hyperDM(adopted: true), sourceLocation: sourceLocation)
        #expect(job.receivedBytes == state.receivedBytes, sourceLocation: sourceLocation)
        #expect(state.receivedBytes > 0, sourceLocation: sourceLocation)

        let handle = try FileHandle(forReadingFrom: URL(filePath: state.partPath))
        defer { try? handle.close() }
        #expect(try handle.seekToEnd() == UInt64(download.size), sourceLocation: sourceLocation)
        let content = RangeContent(seed: download.seed, size: download.size)
        for segment in state.segments {
            var position = segment.start
            while position < segment.cursor {
                let end = min(segment.cursor, position + 1 << 20)
                try handle.seek(toOffset: UInt64(position))
                let found = try handle.read(upToCount: Int(end - position))
                #expect(found == content.data(position..<end), "bytes \(position)..<\(end)", sourceLocation: sourceLocation)
                position = end
            }
        }
        return state
    }
}

extension ImportReport {
    func entry(_ id: Job.ID) -> Entry? { jobs.first { $0.id == id } }
}

extension ImportPlan {
    func action(_ id: Job.ID) -> PlannedAction? { jobs.first { $0.id == id }?.action }
}
