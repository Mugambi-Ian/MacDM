import Foundation
import MacDMModels

/// `jobs.json`, with every job held in memory and debounced writes.
///
/// A change is written one second after the first change not yet on disk; later changes join that
/// write rather than postpone it, so a stream of updates cannot keep the file stale. Secret headers
/// and user-info in URLs are never written.
public actor FileJobStore: JobStoring {
    private let paths: AppPaths
    private let clock: any Clock<Duration>
    private let migrations: [Int: JobsFile.Migration]

    /// nil where a job was removed, until the next `compact`: closing the gap each time would make
    /// clearing a long list take minutes.
    private var jobs: [Job?] = []
    private var indexByID: [Job.ID: Int] = [:]
    /// Each job's bytes; missing for jobs changed since they were last encoded.
    private var encoded: [Job.ID: Data] = [:]
    /// For the tests: how many jobs were encoded so far.
    private(set) var encodings = 0
    private var loaded = false
    private var readOnly = false
    private var dirty = false
    private var pendingWrite: Task<Void, Never>?
    private var loadNotice: StoreNotice?

    public init(paths: AppPaths, clock: any Clock<Duration> = ContinuousClock()) {
        self.init(paths: paths, clock: clock, migrations: [:])
    }

    /// Tests register their own migrations: version 1 is the first, so there are none yet.
    init(paths: AppPaths, clock: any Clock<Duration>, migrations: [Int: JobsFile.Migration]) {
        self.paths = paths
        self.clock = clock
        self.migrations = migrations
    }

    public func loadAll() async throws -> [Job] {
        try loadIfNeeded()
        return compact()
    }

    public func upsert(_ job: Job) async {
        guard prepareForChange() else { return }
        if let index = indexByID[job.id] {
            guard jobs[index] != job else { return }
            jobs[index] = job
        } else {
            indexByID[job.id] = jobs.count
            jobs.append(job)
        }
        encoded[job.id] = nil
        scheduleWrite()
    }

    public func remove(_ id: Job.ID) async {
        guard prepareForChange(), let index = indexByID.removeValue(forKey: id) else { return }
        jobs[index] = nil
        encoded[id] = nil
        scheduleWrite()
    }

    /// Writes now anything not yet on disk; the app calls it on quit.
    public func flush() async throws {
        try loadIfNeeded()
        try writeIfDirty()
    }

    /// Set by `loadAll`.
    public func notice() async -> StoreNotice? { loadNotice }

    // MARK: - Loading

    /// A change made before `loadAll` must not replace the list on disk, so it loads first. When the
    /// file cannot even be read, the change is dropped and nothing is written over it.
    private func prepareForChange() -> Bool {
        do {
            try loadIfNeeded()
            return true
        } catch {
            StoreFiles.log.error("Job list unreadable, change not saved: \(error, privacy: .private)")
            return false
        }
    }

    private func loadIfNeeded() throws {
        guard !loaded else { return }
        try StoreFiles.prepareDataDirectory(paths)
        StoreFiles.removeTemporaries(of: paths.jobsFile)
        StoreFiles.removeTemporaries(of: paths.jobsBackupFile)

        var primaryDamaged = false
        do {
            if let data = try StoreFiles.read(paths.jobsFile, limit: JobsFile.sizeLimit) {
                let contents = try JobsFile.decode(data, migrations: migrations)
                adopt(contents)
                if !readOnly { backUp(data) }
                return
            }
        } catch let error as DecodingError {
            StoreFiles.log.error("jobs.json does not decode: \(error, privacy: .private)")
            primaryDamaged = true
        } catch StoreError.tooLarge {
            primaryDamaged = true
        }

        // Missing or damaged: fall back to the copy made at the last successful launch.
        var backup: JobsFile.Contents?
        var backupDamaged = false
        do {
            if let data = try StoreFiles.read(paths.jobsBackupFile, limit: JobsFile.sizeLimit) {
                backup = try JobsFile.decode(data, migrations: migrations)
            }
        } catch is DecodingError {
            backupDamaged = true
        } catch StoreError.tooLarge {
            backupDamaged = true
        }

        let corrupt = primaryDamaged ? try StoreFiles.quarantine(paths.jobsFile) : nil
        if let backup {
            adopt(backup)
            if !readOnly {
                loadNotice = .recoveredFromBackup
                scheduleWrite()
            }
            return
        }
        // Keep the damaged copy too: the next successful launch would write over it.
        let corruptBackup = backupDamaged
            ? try StoreFiles.quarantine(paths.jobsBackupFile, suffix: "-backup") : nil
        if let file = corrupt ?? corruptBackup { loadNotice = .startedEmpty(corruptFile: file) }
        loaded = true
    }

    private func adopt(_ contents: JobsFile.Contents) {
        readOnly = contents.schemaVersion > JobsDocument.currentSchemaVersion
        if readOnly { loadNotice = .readOnlyNewerSchema(version: contents.schemaVersion) }
        var changed = contents.schemaVersion < JobsDocument.currentSchemaVersion
        jobs = []
        indexByID = [:]
        encoded = [:]
        for (offset, stored) in contents.jobs.enumerated() where indexByID[stored.id] == nil {
            var job = stored
            job.recoverAfterLaunch()
            if job.status != stored.status {
                changed = true
            } else if offset < contents.encoded.count, !Self.holdsSecrets(job) {
                encoded[job.id] = contents.encoded[offset]
            }
            indexByID[job.id] = jobs.count
            jobs.append(job)
        }
        loaded = true
        if changed, !readOnly { scheduleWrite() }
    }

    private func backUp(_ data: Data) {
        do {
            try AtomicFile.write(data, to: paths.jobsBackupFile, permissions: 0o600)
        } catch {
            StoreFiles.log.error("Could not back up jobs.json: \(error, privacy: .private)")
        }
    }

    @discardableResult
    private func compact() -> [Job] {
        let present = jobs.compactMap(\.self)
        if present.count < jobs.count {
            jobs = present
            indexByID = Dictionary(uniqueKeysWithValues: present.enumerated().map { ($0.element.id, $0.offset) })
        }
        return present
    }

    // MARK: - Writing

    private func scheduleWrite() {
        guard !readOnly else { return }
        dirty = true
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [clock] in
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
            self.debounceElapsed()
        }
    }

    private func debounceElapsed() {
        guard !Task.isCancelled else { return }
        pendingWrite = nil
        do {
            try writeIfDirty()
        } catch {
            StoreFiles.log.error("Could not write jobs.json: \(error, privacy: .private)")
            scheduleWrite()
        }
    }

    private func writeIfDirty() throws {
        guard dirty, !readOnly else { return }
        let jobs = compact()
        var elements: [Data] = []
        elements.reserveCapacity(jobs.count)
        for job in jobs {
            if let bytes = encoded[job.id] {
                elements.append(bytes)
            } else {
                let bytes = try JobsFile.encode(Self.persistable(job))
                encoded[job.id] = bytes
                encodings += 1
                elements.append(bytes)
            }
        }
        try StoreFiles.prepareDataDirectory(paths)
        try AtomicFile.write(JobsFile.assemble(elements), to: paths.jobsFile, permissions: 0o600, durability: .drive)
        dirty = false
        pendingWrite?.cancel()
        pendingWrite = nil
    }

    /// Secrets belong in the secret store (spec/02 section 6). Should one reach a job anyway, it
    /// stays out of the file.
    private static func persistable(_ job: Job) -> Job {
        guard holdsSecrets(job) else { return job }
        var job = job
        job.request.headers.removeAll(where: \.isSecret)
        job.request.referer = job.request.referer.map(withoutUserInfo)
        for index in job.sources.indices { job.sources[index].url = withoutUserInfo(job.sources[index].url) }
        return job
    }

    private static func holdsSecrets(_ job: Job) -> Bool {
        job.request.headers.contains(where: \.isSecret)
            || job.request.referer.map(hasUserInfo) == true
            || job.sources.contains { hasUserInfo($0.url) }
    }

    private static func hasUserInfo(_ url: URL) -> Bool { url.user() != nil || url.password() != nil }

    private static func withoutUserInfo(_ url: URL) -> URL {
        guard hasUserInfo(url), var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }
}
