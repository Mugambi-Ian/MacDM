import Foundation
import MacDMModels

/// An in-memory stand-in for `QueueController`: it keeps jobs in memory and makes up their progress.
/// It never touches the network.
actor SampleQueue: QueueFacade {
    private var jobs: [Job.ID: Job] = [:]
    private var subscribers: [UUID: AsyncStream<QueueEvent>.Continuation] = [:]
    private var runs: [Job.ID: Run] = [:]
    private var processing: [Job.ID: Duration] = [:]
    private var forced: Set<Job.ID> = []
    private var ticker: Task<Void, Never>?
    private var nextIndex = 0

    private let settingsStore: any SettingsStoring
    private var settings = Settings()
    private let writesPlaceholderFiles: Bool
    private let simulates: Bool

    private struct Run {
        var segments: [SegmentSnapshot]
        var total: Int64
        var speed: Double
        var connections: Int
        var failsAt: Int64?
    }

    private static let tickLength = Duration.milliseconds(250)

    /// `simulates: false` leaves time to `tick(_:)`, for tests.
    init(settings: any SettingsStoring, writesPlaceholderFiles: Bool = false, simulates: Bool = true) {
        settingsStore = settings
        self.writesPlaceholderFiles = writesPlaceholderFiles
        self.simulates = simulates
    }

    // MARK: Events

    func events() async -> AsyncStream<QueueEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: QueueEvent.self)
        let key = UUID()
        subscribers[key] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(key) } }
        for job in ordered() {
            continuation.yield(.jobChanged(job))
            if let run = runs[job.id] { continuation.yield(.progress(progress(job.id, run))) }
        }
        continuation.yield(.summary(summary()))
        return stream
    }

    private func unsubscribe(_ key: UUID) { subscribers[key] = nil }

    private func emit(_ event: QueueEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func changed(_ job: Job) {
        jobs[job.id] = job
        emit(.jobChanged(job))
    }

    // MARK: Lifecycle

    func start() async throws {
        settings = (try? await settingsStore.load()) ?? settings
        schedule()
    }

    func shutDown() async {
        ticker?.cancel()
        ticker = nil
    }

    func allJobs() async -> [Job] { ordered() }

    private func ordered() -> [Job] {
        jobs.values.sorted { ($0.queueIndex, $0.createdAt) < ($1.queueIndex, $1.createdAt) }
    }

    // MARK: Commands

    @discardableResult
    func add(_ drafts: [JobDraft]) async -> [Job.ID] {
        await submit(drafts).compactMap(\.addedID)
    }

    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        let outcomes = drafts.map(accept)
        schedule()
        return outcomes
    }

    private func accept(_ draft: JobDraft) -> AddOutcome {
        let (url, userInfo) = draft.url.separatingUserInfo()
        guard url.isWebURL else { return .rejected(EngineError.invalidURL.jobError()) }
        if !draft.allowDuplicate {
            let same = jobs.values.filter { $0.primaryURL == url }
            if let existing = same.first(where: { $0.status != .completed }) { return .duplicate(existing: existing.id) }
            if let existing = same.first { return .duplicateCompleted(existing: existing.id) }
        }
        let name = FileName.sanitise(draft.name ?? url.lastPathComponent)
        var request = draft.request
        request.hasCookie = draft.secrets.cookie != nil
        request.hasAuthorization = draft.secrets.authorization != nil || userInfo != nil
        nextIndex += 1
        let job = Job(
            kind: draft.kind ?? .http, name: name, explicitName: draft.explicitName,
            sources: [Source(url: url)] + draft.mirrors.map { Source(url: $0.separatingUserInfo().url, role: .mirror) },
            destinationDirectory: draft.destinationDirectory ?? settings.downloadDirectory,
            totalBytes: draft.expectedSize ?? Self.madeUpSize(url),
            status: draft.startPaused ? .paused : .queued,
            category: draft.category, autoCategory: draft.category == nil, priority: draft.priority,
            queueIndex: nextIndex,
            connectionPolicy: draft.connectionPolicy ?? settings.defaultConnectionPolicy,
            speedLimit: draft.speedLimit, request: request,
            expectedSHA256: draft.expectedSHA256, origin: draft.origin)
        changed(job)
        return .added(job.id)
    }

    func insert(_ newJobs: [Job]) async {
        for var job in newJobs where jobs[job.id] == nil {
            job.recoverAfterLaunch()
            nextIndex = max(nextIndex, job.queueIndex)
            changed(job)
        }
        schedule()
    }

    func resume(_ ids: [Job.ID]) async {
        for id in ids {
            guard var job = jobs[id], job.status == .paused || job.status == .failed else { continue }
            job.transition(to: .queued)
            job.lastError = nil
            changed(job)
        }
        schedule()
    }

    func pause(_ ids: [Job.ID]) async {
        for id in ids { stop(id) }
        schedule()
    }

    private func stop(_ id: Job.ID) {
        guard var job = jobs[id], [.queued, .running, .waiting, .failed].contains(job.status) else { return }
        if let run = runs.removeValue(forKey: id) { job.receivedBytes = received(run) }
        forced.remove(id)
        job.transition(to: .paused)
        changed(job)
    }

    func startNow(_ ids: [Job.ID]) async {
        for id in ids {
            guard var job = jobs[id], [.queued, .paused, .waiting, .failed].contains(job.status) else { continue }
            if job.status != .queued { job.transition(to: .queued) }
            job.lastError = nil
            forced.insert(id)
            begin(&job)
        }
        schedule()
    }

    func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async {
        for id in ids where jobs.removeValue(forKey: id) != nil {
            runs[id] = nil
            processing[id] = nil
            forced.remove(id)
            emit(.jobRemoved(id))
        }
        schedule()
    }

    func restart(_ ids: [Job.ID]) async {
        for id in ids {
            guard var job = jobs[id], job.status != .processing else { continue }
            runs[id] = nil
            forced.remove(id)
            if job.status == .running { job.transition(to: .paused) }
            if job.status != .queued { job.transition(to: .queued) }
            job.receivedBytes = 0
            job.finalPath = nil
            job.completedAt = nil
            job.lastError = nil
            changed(job)
        }
        schedule()
    }

    func move(_ ids: [Job.ID], before: Job.ID?) async {
        let moving = ids.compactMap { jobs[$0] }
        let movingIDs = Set(ids)
        if let before, movingIDs.contains(before) { return }
        var order = ordered().filter { !movingIDs.contains($0.id) }
        let index = before.flatMap { target in order.firstIndex { $0.id == target } } ?? order.endIndex
        order.insert(contentsOf: moving, at: index)
        for (position, job) in order.enumerated() where job.queueIndex != position + 1 {
            var moved = job
            moved.queueIndex = position + 1
            changed(moved)
        }
        nextIndex = order.count
    }

    func setPriority(_ ids: [Job.ID], _ p: Int) async {
        for id in ids {
            guard var job = jobs[id], job.priority != p else { continue }
            job.priority = p
            changed(job)
        }
        schedule()
    }

    func update(_ id: Job.ID, _ change: JobEdit) async {
        guard var job = jobs[id] else { return }
        switch change {
        case .name(let name):
            job.name = FileName.sanitise(name)
            job.explicitName = true
            if job.autoCategory { job.category = .classify(fileName: job.name) }
        case .destinationDirectory(let path): job.destinationDirectory = path
        case .speedLimit(let limit): job.speedLimit = limit
        case .connectionPolicy(let policy): job.connectionPolicy = policy
        case .expectedSHA256(let hash): job.expectedSHA256 = hash
        case .mirrors(let urls):
            job.sources = Array(job.sources.prefix(1)) + urls.map { Source(url: $0, role: .mirror) }
        case .category(let category):
            job.category = category ?? .classify(fileName: job.name)
            job.autoCategory = category == nil
        case .request(let request): job.request = request
        case .secrets(let secrets):
            job.request.hasCookie = secrets.cookie != nil
            job.request.hasAuthorization = secrets.authorization != nil
        case .media(let selection): job.media = selection
        case .postActions(let actions): job.postActions = actions
        case .torrentFiles(let files): job.torrent?.files = files
        case .seedPolicy(let policy): job.torrent?.seedPolicy = policy
        case .torrentOptions(let options): job.torrent?.options = options
        }
        changed(job)
    }

    func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]] {
        guard var job = jobs[id], var torrent = job.torrent else { throw .notActive }
        try torrent.setTrackers(tiers)
        job.torrent = torrent
        changed(job)
        return torrent.trackers
    }

    func trackerAddresses(_ id: Job.ID) async -> [[String]] { jobs[id]?.torrent?.trackers ?? [] }

    func setExtraction(_ id: Job.ID, _ result: ExtractionResult?) async {
        guard var job = jobs[id], job.extraction != result else { return }
        job.extraction = result
        changed(job)
    }

    func updateLink(_ id: Job.ID, newURL: URL, secrets: JobSecrets?) async throws {
        guard var job = jobs[id] else { throw EngineError.jobNotFound }
        guard newURL.isWebURL, !job.sources.isEmpty else { throw EngineError.invalidURL }
        job.sources[0] = Source(url: newURL.separatingUserInfo().url)
        job.lastError = nil
        changed(job)
    }

    func pauseAll() async {
        for job in ordered() where [.queued, .running, .waiting].contains(job.status) { stop(job.id) }
        emit(.summary(summary()))
    }

    func resumeAll() async {
        await resume(ordered().filter { $0.status == .paused }.map(\.id))
    }

    func settingsDidChange() async {
        settings = (try? await settingsStore.load()) ?? settings
        schedule()
    }

    // MARK: Probe

    func probe(_ request: JobRequest) async throws -> ProbeResult {
        if simulates { try await Task.sleep(for: .milliseconds(200)) }
        guard let url = request.sources.first?.url, url.isWebURL else { throw EngineError.invalidURL }
        let text = url.absoluteString
        if text.contains("expired") { throw EngineError.linkExpired(host: url.host() ?? "") }
        if text.contains("private") { throw EngineError.authenticationRequired(host: url.host() ?? "") }
        return ProbeResult(fileName: FileName.sanitise(url.lastPathComponent), total: Self.madeUpSize(url),
                           isRanged: !text.contains("norange"), finalURL: url)
    }

    /// Stable for a URL, between 20 MB and about 2 GB.
    private static func madeUpSize(_ url: URL) -> Int64 {
        let seed = url.absoluteString.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
        return 20_000_000 + Int64(seed % 2_000_000_000)
    }

    // MARK: Scheduling

    private func schedule() {
        let limit = settings.maxRunningJobs
        let used = runs.keys.filter { !forced.contains($0) }.count
        var slots = limit == 0 ? Int.max : max(0, limit - used)
        if slots > 0 {
            let queued = jobs.values.filter { $0.status == .queued }.sorted {
                ($1.priority, $0.queueIndex, $0.createdAt) < ($0.priority, $1.queueIndex, $1.createdAt)
            }
            for var job in queued where slots > 0 {
                begin(&job)
                slots -= 1
            }
        }
        emit(.summary(summary()))
        startTicker()
    }

    private func begin(_ job: inout Job) {
        job.transition(to: .running)
        job.startedAt = job.startedAt ?? Date.now.roundedToMilliseconds
        let total = job.totalBytes ?? Self.madeUpSize(job.primaryURL ?? URL(filePath: "/"))
        job.totalBytes = total
        let start = min(max(job.receivedBytes, 0), total)
        let count = 16
        let size = max(1, total / Int64(count))
        var segments: [SegmentSnapshot] = []
        var from: Int64 = 0
        for index in 0..<count where from < total {
            let end = index == count - 1 ? total : min(total, from + size)
            let done = Int64(Double(end - from) * Double(start) / Double(total))
            segments.append(SegmentSnapshot(start: from, end: end, cursor: from + done, state: .active,
                                            sourceIndex: index % max(1, job.sources.count)))
            from = end
        }
        let seed = job.id.uuid.0
        let failing = job.primaryURL?.absoluteString.contains("fail") == true
        runs[job.id] = Run(segments: segments, total: total, speed: 1_500_000 + Double(seed) * 24_000,
                           connections: 8, failsAt: failing ? total / 2 : nil)
        changed(job)
        if let run = runs[job.id] { emit(.progress(progress(job.id, run))) }
    }

    private func startTicker() {
        guard simulates, ticker == nil, !runs.isEmpty || !processing.isEmpty else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickLength)
                guard !Task.isCancelled, let self, await self.tick(Self.tickLength) else { break }
            }
            await self?.tickerStopped()
        }
    }

    private func tickerStopped() {
        ticker = nil
        startTicker()
    }

    /// Advances the simulation. Returns false when there is nothing left to do.
    @discardableResult
    func tick(_ elapsed: Duration) -> Bool {
        let seconds = elapsed / .seconds(1)
        var finished: [Job.ID] = []
        var failed: [Job.ID] = []
        for (id, var run) in runs {
            guard let job = jobs[id] else { continue }
            if case .adaptive(let ceiling) = job.connectionPolicy {
                run.connections = min(ceiling, run.connections + 1)
            } else {
                run.connections = job.connectionPolicy.maximum
            }
            var budget = Int64(currentSpeed(job, run) * seconds)
            var open = run.segments.filter { $0.cursor < $0.end }.count
            for index in run.segments.indices where run.segments[index].cursor < run.segments[index].end {
                let step = min(run.segments[index].end - run.segments[index].cursor, budget / Int64(max(1, open)))
                run.segments[index].cursor += open == 1 ? min(budget, run.segments[index].end - run.segments[index].cursor) : step
                budget -= step
                open -= 1
                if run.segments[index].cursor == run.segments[index].end { run.segments[index].state = .complete }
            }
            runs[id] = run
            let done = received(run)
            if let limit = run.failsAt, done >= limit {
                failed.append(id)
            } else if done >= run.total {
                finished.append(id)
            } else {
                emit(.progress(progress(id, run)))
            }
        }
        for id in failed { fail(id) }
        for id in finished { finishBytes(id) }
        for (id, left) in processing {
            if left > elapsed { processing[id] = left - elapsed } else { complete(id) }
        }
        if !finished.isEmpty || !failed.isEmpty { schedule() } else { emit(.summary(summary())) }
        return !runs.isEmpty || !processing.isEmpty
    }

    private func fail(_ id: Job.ID) {
        guard var job = jobs[id], let run = runs.removeValue(forKey: id) else { return }
        forced.remove(id)
        job.receivedBytes = received(run)
        job.transition(to: .failed)
        job.lastError = EngineError.linkExpired(host: job.host ?? "").jobError()
        changed(job)
    }

    private func finishBytes(_ id: Job.ID) {
        guard var job = jobs[id], let run = runs.removeValue(forKey: id) else { return }
        forced.remove(id)
        job.receivedBytes = run.total
        job.transition(to: .processing)
        processing[id] = .seconds(1)
        changed(job)
        emit(.activity(id, JobActivity(stage: .verifying)))
    }

    private func complete(_ id: Job.ID) {
        processing[id] = nil
        guard var job = jobs[id] else { return }
        job.transition(to: .completed)
        job.completedAt = Date.now.roundedToMilliseconds
        job.finalPath = writesPlaceholderFiles
            ? Self.writePlaceholder(job)
            : URL(filePath: job.destinationDirectory).appending(path: job.name).path(percentEncoded: false)
        changed(job)
        emit(.activity(id, JobActivity()))
    }

    /// A few bytes standing in for a download, never overwriting anything.
    static func writePlaceholder(_ job: Job) -> String {
        let directory = URL(filePath: job.destinationDirectory, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: FileName.deduplicated(job.name, in: directory))
        try? Data("MacDM sample file\n".utf8).write(to: url, options: .withoutOverwriting)
        return url.path(percentEncoded: false)
    }

    // MARK: Numbers

    private func received(_ run: Run) -> Int64 { run.segments.reduce(0) { $0 + $1.cursor - $1.start } }

    private func currentSpeed(_ job: Job, _ run: Run) -> Double {
        var speed = run.speed * (0.9 + Double.random(in: 0...0.2))
        if settings.limitEnabled, settings.globalLimit > 0 {
            speed = min(speed, Double(settings.globalLimit) / Double(max(1, runs.count)))
        }
        if let limit = job.speedLimit, limit > 0 { speed = min(speed, Double(limit)) }
        return speed
    }

    private func progress(_ id: Job.ID, _ run: Run) -> JobProgress {
        let job = jobs[id]
        let done = received(run)
        let speed = job.map { currentSpeed($0, run) } ?? run.speed
        let sources = (job?.sources ?? []).enumerated().map { index, source in
            SourceStatus(index: index, host: source.url.host() ?? "", role: source.role, state: .ok,
                         bytes: run.segments.filter { $0.sourceIndex == index }.reduce(0) { $0 + $1.cursor - $1.start })
        }
        return JobProgress(
            jobID: id, received: done, total: run.total, bytesPerSecond: speed,
            eta: speed > 0 ? .seconds(Double(run.total - done) / speed) : nil,
            connectionsActive: run.connections, connectionsTarget: job?.connectionPolicy.maximum ?? run.connections,
            resumable: job?.primaryURL?.absoluteString.contains("norange") != true,
            segments: run.segments, sources: sources)
    }

    private func summary() -> QueueSummary {
        var speed = 0.0
        var received: Int64 = 0
        var total: Int64 = 0
        for (id, run) in runs {
            if let job = jobs[id] { speed += currentSpeed(job, run) }
            received += self.received(run)
            total += run.total
        }
        var queued = 0
        var waiting = 0
        for job in jobs.values {
            if job.status == .queued { queued += 1 }
            if job.status == .waiting { waiting += 1 }
        }
        return QueueSummary(
            running: runs.count, queued: queued, waiting: waiting, totalBytesPerSecond: speed,
            aggregateFraction: total > 0 ? Double(received) / Double(total) : nil,
            effectiveGlobalLimit: settings.limitEnabled && settings.globalLimit > 0 ? settings.globalLimit : nil)
    }
}
