import Foundation
import MacDMModels

/// Decides which jobs run (spec/04). The only caller of `Downloading.start` and the only writer of
/// `Job.status`.
///
/// Call `start()` before anything else. State changes are made synchronously on the actor, so no
/// command ever sees a half-applied change; calls into the other modules are made from tasks that
/// are ordered per job (see `Execution.swift`).
public actor QueueController: DraftAccepting, JobInserting {
    let engine: any Downloading
    let media: any MediaDownloading
    let post: any PostProcessing
    /// nil: torrents are refused.
    let torrents: (any TorrentDownloading)?
    let torrentFiles: (any TorrentFileStoring)?
    let jobStore: any JobStoring
    let resumeStore: any ResumeStoring
    let secretStore: any SecretStoring
    let settingsStore: any SettingsStoring
    let system: any SystemConditions
    let clock: any Clock<Duration>
    let environment: QueueEnvironment

    var jobs: [Job.ID: Job] = [:] { didSet { addIndex = nil } }
    /// What adding needs to know of the list; nil after any change. Without it a long pasted list of
    /// links goes through all the jobs once for each link.
    var addIndex: AddIndex?
    var settings = Settings()
    var isStarted = false
    var isShutDown = false

    /// Jobs with a download or post-processing task.
    var runs: [Job.ID: Run] = [:]
    /// The last thing still winding down for a job. A new run waits for it.
    var teardowns: [Job.ID: Task<Void, Never>] = [:]
    /// Started by the owner with `startNow`: ignores the slot limit and schedule.
    var startedNow: Set<Job.ID> = []
    /// Jobs the engine paused by itself. They stay `waiting` until the hold is cleared.
    var engineHolds: [Job.ID: WaitReason] = [:]
    /// What each disk hold waits for.
    var diskHolds: [Job.ID: DiskHold] = [:]
    var holdPoll: Task<Void, Never>?
    /// The path as last reported, and as taken into use after the debounce.
    var rawNetwork = NetworkState()
    var network = NetworkState()
    var pendingNetwork: NetworkState?
    var networkDebounceTimer: Task<Void, Never>?
    var networkGraceTimer: Task<Void, Never>?
    /// The path has been lost for 30 s, so running jobs stop.
    var networkGraceExpired = false
    var timetable: Timetable?
    var boundaryTimer: (date: Date, task: Task<Void, Never>)?
    /// When the next completed download is old enough to leave the list.
    var expiryTimer: (date: Date, task: Task<Void, Never>)?
    var monitors: [Task<Void, Never>] = []
    var activities: [Job.ID: JobActivity] = [:]
    var latestProgress: [Job.ID: JobProgress] = [:]
    var retries: [Job.ID: Task<Void, Never>] = [:]
    /// Failures in a row that were tried again, and what had arrived at the last of them.
    var retryCounts: [Job.ID: Int] = [:]
    var retryMarks: [Job.ID: Int64] = [:]
    /// Of the retries that are waited for now.
    var retryNotes: [Job.ID: RetryNote] = [:]

    /// Completed torrents that are seeding now.
    var seeds: [Job.ID: Seed] = [:]
    var slowTorrents = SlowTorrents()
    var slowTimer: (date: Date, task: Task<Void, Never>)?
    /// Seeding that ended by itself: not tried again until something changes.
    var seedHolds: Set<Job.ID> = []
    /// Downloads whose files are being moved, renamed or deleted, or whose folder is being renamed. They
    /// do not start meanwhile.
    var fileWork: [Job.ID: FileWork] = [:]
    /// Completed files that are on their way to another folder.
    var relocating: Set<Job.ID> = []
    /// Magnet links that the Add sheet is asking about, by info-hash.
    var previews: [String: Preview] = [:]
    var watchFolder: (choice: WatchFolderChoice, folder: WatchFolder)?
    var watchFolderListeners: [UUID: AsyncStream<WatchFolderProblem>.Continuation] = [:]
    /// Metainfo of torrents taken off the list, for undo.
    var removedMetainfo: [(hash: String, data: Data)] = []
    /// The part of the global limit that torrents have.
    var pushedTorrentShare: Int64?
    var torrentChain: Task<Void, Never>?

    var subscribers: [UUID: AsyncStream<QueueEvent>.Continuation] = [:]
    var summaryCooldown: Task<Void, Never>?
    var summaryIsStale = false

    var pushedLimits = Limits()
    var pushedPolicies: [Job.ID: ConnectionPolicy] = [:]
    var storeChain: Task<Void, Never>?
    var engineChain: Task<Void, Never>?

    /// `now` and `calendar` are what the schedule is read against; they must move with `clock`.
    public init(engine: any Downloading, media: any MediaDownloading, post: any PostProcessing,
                jobs: any JobStoring, resume: any ResumeStoring, secrets: any SecretStoring,
                settings: any SettingsStoring, system: any SystemConditions, clock: any Clock<Duration>,
                now: @escaping @Sendable () -> Date = { Date.now },
                calendar: @escaping @Sendable () -> Calendar = { Calendar.current },
                torrents: (any TorrentDownloading)? = nil, torrentFiles: (any TorrentFileStoring)? = nil,
                trash: (@Sendable (URL) async throws -> Void)? = nil) {
        var environment = QueueEnvironment(now: now, calendar: calendar)
        environment.trash = trash
        self.init(engine: engine, media: media, post: post, jobs: jobs, resume: resume, secrets: secrets,
                  settings: settings, system: system, clock: clock,
                  environment: environment, torrents: torrents, torrentFiles: torrentFiles)
    }

    init(engine: any Downloading, media: any MediaDownloading, post: any PostProcessing,
         jobs: any JobStoring, resume: any ResumeStoring, secrets: any SecretStoring,
         settings: any SettingsStoring, system: any SystemConditions, clock: any Clock<Duration>,
         environment: QueueEnvironment, torrents: (any TorrentDownloading)? = nil,
         torrentFiles: (any TorrentFileStoring)? = nil) {
        self.torrents = torrents
        self.torrentFiles = torrentFiles
        self.environment = environment
        self.engine = engine
        self.media = media
        self.post = post
        self.jobStore = jobs
        self.resumeStore = resume
        self.secretStore = secrets
        self.settingsStore = settings
        self.system = system
        self.clock = clock
    }

    /// Each call returns an independent stream. It begins with `.jobChanged` for every job already
    /// loaded, then a `.summary`.
    public func events() -> AsyncStream<QueueEvent> {
        let (stream, continuation) = AsyncStream<QueueEvent>.makeStream()
        let key = UUID()
        for job in orderedJobs() { continuation.yield(.jobChanged(job)) }
        continuation.yield(.summary(makeSummary()))
        for (id, activity) in activities { continuation.yield(.activity(id, activity)) }
        subscribers[key] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(key) }
        }
        return stream
    }

    // MARK: Lifecycle

    /// Loads jobs and settings, recovers interrupted jobs, takes the current network state, and runs
    /// the scheduler once.
    public func start() async throws {
        guard !isStarted, !isShutDown else { return }
        let loadedSettings = try await settingsStore.load()
        let loadedJobs = try await jobStore.loadAll()
        let places = await torrents?.settleMoves(loadedJobs.filter { $0.torrent != nil }) ?? [:]
        let updates = system.networkUpdates()
        var initialNetwork: NetworkState?
        for await state in updates {
            initialNetwork = state
            break
        }
        guard !isStarted, !isShutDown else { return }
        settings = loadedSettings
        // A summary asked for before now was worked out from the default settings.
        timetable = nil
        let knownFiles = Set(loadedJobs.compactMap(\.finalPath))
        for var job in loadedJobs where jobs[job.id] == nil {
            let saved = job.status
            job.recoverAfterLaunch()
            if job.kind.isStream, !environment.streamingVideo, job.status != .completed {
                job.status = .failed
                job.lastError = .streamingUnavailable
            }
            if saved == .processing { finishInterruptedTorrent(&job) }
            if saved == .processing || saved == .running { finishInterruptedDownload(&job, knownFiles: knownFiles) }
            let place = places[job.id]
            followFiles(place, &job)
            jobs[job.id] = job
            if job.status != saved || place != nil { persist(job) }
        }
        isStarted = true
        if let initialNetwork {
            rawNetwork = initialNetwork
            network = initialNetwork
        }
        monitor(network: updates, events: system.systemEvents())
        for job in orderedJobs() { emit(.jobChanged(job)) }
        removeExpired()
        reschedule()
        summaryChanged()
        updateWatchFolder()
        await settle()
    }

    /// Quit: checkpoints and stops running jobs, saves them as `queued`, and flushes the store.
    public func shutDown() async {
        guard !isShutDown else { return }
        isShutDown = true
        for task in retries.values { task.cancel() }
        retries = [:]
        summaryCooldown?.cancel()
        summaryCooldown = nil
        stopMonitoring()
        updateWatchFolder()

        for (id, run) in runs {
            // A job in `processing` keeps that status: launch recovery queues it again, unless
            // post-processing still reports success while it is being cancelled.
            if jobs[id]?.status == .running { setStatus(id, .queued) }
            stopRun(run, .quit)
        }
        for id in Array(seeds.keys) { stopSeed(id) }
        await cancelFileWork(Array(fileWork.keys))
        for task in Array(teardowns.values) { await task.value }
        await torrentChain?.value
        await torrents?.shutDown()
        await settle()
        try? await jobStore.flush()
        updatePower()
        for continuation in subscribers.values { continuation.finish() }
        subscribers = [:]
        for listener in watchFolderListeners.values { listener.finish() }
        watchFolderListeners = [:]
    }

    /// Every job, in queue order.
    public func allJobs() async -> [Job] { orderedJobs() }

    // MARK: Commands (all idempotent)

    /// Ids of the jobs that were added. Use `submit` to learn about duplicates.
    @discardableResult
    public func add(_ drafts: [JobDraft]) async -> [Job.ID] {
        await submit(drafts).compactMap(\.addedID)
    }

    public func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        var outcomes: [AddOutcome] = []
        var directories: Set<String> = []
        for draft in drafts {
            switch await resolveTorrent(draft) {
            case .success(let draft):
                let outcome = accept(draft)
                outcomes.append(outcome)
                if let id = outcome.addedID, let job = jobs[id] { directories.insert(job.destinationDirectory) }
            case .failure(let refusal): outcomes.append(.rejected(refusal.error))
            }
        }
        for directory in directories { assignArchiveSets(in: directory) }
        reschedule()
        await settle()
        return outcomes
    }

    public func insert(_ newJobs: [Job]) async {
        guard !isShutDown else { return }
        var usedIndexes = Set(jobs.values.map(\.queueIndex))
        var nextIndex = (usedIndexes.max() ?? 0) + 1
        var added: [Job] = []
        for var job in newJobs.sorted(by: { $0.queueIndex < $1.queueIndex }) where jobs[job.id] == nil {
            job.recoverAfterLaunch()
            if usedIndexes.contains(job.queueIndex) {
                job.queueIndex = nextIndex
            }
            usedIndexes.insert(job.queueIndex)
            nextIndex = max(nextIndex, job.queueIndex + 1)
            jobs[job.id] = job
            restoreMetainfo(of: job)
            added.append(job)
        }
        for job in added {
            persist(job)
            emit(.jobChanged(job))
        }
        for directory in Set(added.map(\.destinationDirectory)) { assignArchiveSets(in: directory) }
        summaryChanged()
        reschedule()
        await settle()
    }

    /// Paused or failed to queued.
    public func resume(_ ids: [Job.ID]) async {
        guard !isShutDown else { return }
        for id in ids { requeue(id) }
        reschedule()
        await settle()
    }

    public func pause(_ ids: [Job.ID]) async {
        guard !isShutDown else { return }
        var stopping: [Task<Void, Never>] = []
        for id in ids {
            guard let job = jobs[id] else { continue }
            if job.status != .completed, job.torrent?.options.isForced == true { change(id) { $0.torrent?.options.isForced = false } }
            switch job.status {
            case .queued, .waiting:
                forget(id)
                setStatus(id, .paused)
            case .running:
                forget(id)
                let run = runs[id]
                setStatus(id, .paused)
                if let run { stopping.append(stopRun(run, .pause)) }
            case .failed where retries[id] != nil:
                forget(id)
                setStatus(id, .paused)
            case .paused, .processing, .completed, .failed:
                break
            }
        }
        reschedule()
        for task in stopping { await task.value }
        await settle()
    }

    /// Runs immediately, ignoring the slot limit and the schedule.
    public func startNow(_ ids: [Job.ID]) async {
        guard !isShutDown else { return }
        for id in ids {
            guard let job = jobs[id], job.status != .completed, job.status != .processing else { continue }
            if job.status != .running && job.status != .queued { requeue(id) }
            engineHolds[id] = nil
            startedNow.insert(id)
        }
        reschedule()
        await settle()
    }

    public func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async {
        guard !isShutDown else { return }
        var discarding: [Task<Void, Never>] = []
        var directories: Set<String> = []
        await cancelFileWork(ids)
        for id in ids {
            guard let job = jobs[id] else { continue }
            directories.insert(job.destinationDirectory)
            discarding.append(drop(job, deletePartFile: partFile == .delete))
        }
        for directory in directories { assignArchiveSets(in: directory) }
        summaryChanged()
        reschedule()
        for task in discarding { await task.value }
        await settle()
    }

    /// Takes back a job that a browser handed over and then kept for itself. Removes it and returns
    /// true if nothing of the file has been received; otherwise it stays, and false is returned.
    /// True also when there is no such job.
    public func withdraw(_ id: Job.ID) async -> Bool {
        guard let job = jobs[id] else { return true }
        let received = max(job.receivedBytes, latestProgress[id]?.received ?? 0)
        guard !isShutDown, received == 0, job.status != .processing, job.status != .completed else { return false }
        await remove([id], partFile: .delete)
        return true
    }

    /// Takes a job off the list. Its sidecar and secrets go with it.
    @discardableResult
    func drop(_ job: Job, deletePartFile: Bool) -> Task<Void, Never> {
        if !deletePartFile { rememberMetainfo(of: job) }
        forget(job.id)
        forgetRetries(job.id)
        activities[job.id] = nil
        latestProgress[job.id] = nil
        jobs[job.id] = nil
        let discarding = discard(job, deletePartFile: deletePartFile)
        unpersist(job.id)
        emit(.jobRemoved(job.id))
        return discarding
    }

    /// Deletes the part file and sidecar and queues from zero.
    public func restart(_ ids: [Job.ID]) async {
        guard !isShutDown else { return }
        var discarding: [Task<Void, Never>] = []
        await cancelFileWork(ids)
        for id in ids {
            guard let job = jobs[id], job.status != .processing else { continue }
            forget(id)
            forgetRetries(id)
            latestProgress[id] = nil
            // Before the status change, so that the new run waits for the old one.
            discarding.append(discard(job, deletePartFile: true))
            change(id) {
                $0.receivedBytes = 0
                $0.totalBytes = nil
                $0.finalPath = nil
                $0.startedAt = nil
                $0.completedAt = nil
                $0.lastError = nil
                $0.warnings = []
                $0.extraction = nil
                $0.verification = .none
                if $0.torrent != nil {
                    $0.torrent?.seeding = .notStarted
                    $0.torrent?.uploadedBytes = 0
                    $0.torrent?.downloadedBytes = 0
                    if $0.torrent?.metadataComplete == true { $0.totalBytes = $0.torrent?.wantedBytes }
                }
            }
            if job.status != .queued { setStatus(id, .queued) }
        }
        reschedule()
        for task in discarding { await task.value }
        await settle()
    }

    /// nil moves to the end. Priority still comes first in the start order.
    public func move(_ ids: [Job.ID], before: Job.ID?) async {
        guard !isShutDown else { return }
        let moving = Set(ids)
        let order = orderedJobs().map(\.id)
        let moved = order.filter { moving.contains($0) }
        var rest = order.filter { !moving.contains($0) }
        var position = rest.endIndex
        if let before {
            // A target that is itself moving stands for the first job after it that stays.
            guard let start = order.firstIndex(of: before) else { return }
            if let anchor = order[start...].first(where: { !moving.contains($0) }) {
                position = rest.firstIndex(of: anchor) ?? rest.endIndex
            }
        }
        rest.insert(contentsOf: moved, at: position)
        for (index, id) in rest.enumerated() { change(id) { $0.queueIndex = index + 1 } }
        reschedule()
        await settle()
    }

    public func setPriority(_ ids: [Job.ID], _ p: Int) async {
        guard !isShutDown else { return }
        for id in ids { change(id) { $0.priority = p } }
        reschedule()
        await settle()
    }

    public func update(_ id: Job.ID, _ edit: JobEdit) async {
        guard !isShutDown else { return }
        if case .torrentFiles(let files) = edit, jobs[id]?.status == .completed { return await reselect(files, of: id) }
        apply(edit, to: id)
        reschedule()
        await settle()
    }

    /// Replaces the primary link and keeps the progress.
    ///
    /// Throws `EngineError.invalidURL`, `.jobNotFound`, `.sourceMismatch`, or
    /// `.jobAlreadyRunning` (the job is still starting up, or is a running media job).
    ///
    /// `secrets`: the cookie and sign-in that a browser gave with the new link. They replace the
    /// saved ones, and the check of the new link is made with them.
    public func updateLink(_ id: Job.ID, newURL: URL, secrets: JobSecrets? = nil) async throws {
        try await replaceLink(id, with: newURL, given: secrets)
        await settle()
    }

    /// "Keep Anyway" after `checksumMismatch`: finalises the kept part file without verifying it.
    /// Does nothing for any other job. The job keeps the hash that was found.
    public func keepAnyway(_ id: Job.ID) async {
        guard !isShutDown, runs[id] == nil, let job = jobs[id], job.status == .failed,
              case .failed(let actual) = job.verification, !actual.isEmpty else { return }
        guard let partPath = (try? resumeStore.load(id))?.partPath,
              FileManager.default.fileExists(atPath: partPath) else {
            change(id) {
                $0.lastError = JobError(code: "partFileMissing",
                                        message: "The downloaded data is missing. Choose Download Again.")
            }
            await settle()
            return
        }
        forget(id)
        keep(id, partPath: partPath)
        await settle()
    }

    public func pauseAll() async {
        await pause(orderedJobs().map(\.id))
    }

    /// Resumes paused jobs and those the engine paused by itself. Failed jobs stay failed.
    public func resumeAll() async {
        await resume(orderedJobs().filter { $0.status == .paused || engineHolds[$0.id] != nil }.map(\.id))
    }

    public func settingsDidChange() async {
        guard let loaded = try? await settingsStore.load(), !isShutDown else { return }
        settings = loaded
        seedHolds = []
        tellTorrents { await $0.settingsDidChange() }
        updateWatchFolder()
        refreshSchedule()
        await settle()
    }

    // MARK: - Shared helpers

    /// Makes a job eligible again at the owner's request.
    func requeue(_ id: Job.ID) {
        guard let job = jobs[id] else { return }
        switch job.status {
        case .paused, .failed:
            forget(id)
            forgetRetries(id)
            change(id) {
                $0.lastError = nil
                // What comes down next has not been checked.
                if case .failed = $0.verification { $0.verification = .none }
            }
            setStatus(id, .queued)
        case .waiting where engineHolds[id] != nil:
            if engineHolds[id] == .retry {
                // The owner does not wait for the retry: it is tried now, and counted from the start.
                forget(id)
                forgetRetries(id)
                change(id) { $0.lastError = nil }
            }
            engineHolds[id] = nil
            setStatus(id, .queued)
        case .queued, .running, .waiting, .processing, .completed:
            break
        }
    }

    /// Drops the runtime decisions about a job that the owner is changing.
    private func forget(_ id: Job.ID) {
        startedNow.remove(id)
        engineHolds[id] = nil
        retries.removeValue(forKey: id)?.cancel()
        retryNotes[id] = nil
    }

    /// The next failure is the first again.
    func forgetRetries(_ id: Job.ID) {
        retryCounts[id] = nil
        retryMarks[id] = nil
    }

    /// Waits for writes and engine settings that are still on their way.
    func settle() async {
        await storeChain?.value
        await engineChain?.value
    }
}
