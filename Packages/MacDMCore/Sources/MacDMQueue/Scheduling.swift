import Foundation
import MacDMModels

/// What the engine is told about speed.
struct Limits: Equatable {
    /// Bytes per second; nil means none.
    var global: Int64?
    /// Running jobs that have a limit of their own.
    var perJob: [Job.ID: Int64] = [:]
}

// The scheduling algorithm (spec/04 section 2).
extension QueueController {
    /// Whether a job may not run now, and why, in the order of spec/04 section 2 step 2. A job that
    /// is already running rides out a lost network for 30 s.
    func blockReason(for job: Job, startedByOwner: Bool) -> WaitReason? {
        if !system.volumeAvailable(job.destinationDirectory) { return .volumeUnavailable }
        if !network.satisfied, job.status != .running || networkGraceExpired { return .network }
        if startedByOwner { return nil }
        if network.constrained, settings.pauseOnConstrainedNetwork { return .constrainedNetwork }
        if network.expensive, settings.pauseOnExpensiveNetwork { return .expensiveNetwork }
        if !currentTimetable().allowed { return .schedule }
        return nil
    }

    /// Why a job the engine paused by itself still waits.
    private func holdReason(_ id: Job.ID) -> WaitReason? {
        guard let hold = engineHolds[id] else { return nil }
        return diskHolds[id] == .volumeUnavailable ? .volumeUnavailable : hold
    }

    /// The limits in force now (spec/04 section 4). Every limit is computed here.
    func currentLimits() -> Limits {
        var limits = Limits()
        limits.global = settings.limitEnabled && settings.globalLimit > 0
            ? settings.globalLimit : currentTimetable().windowLimit
        for job in jobs.values where job.status == .running {
            limits.perJob[job.id] = jobLimit(job)
        }
        return limits
    }

    func jobLimit(_ job: Job) -> Int64? {
        job.speedLimit ?? (settings.defaultJobLimit > 0 ? settings.defaultJobLimit : nil)
    }

    /// Runs after every relevant change.
    func reschedule() {
        guard isStarted, !isShutDown else { return }

        stopBlockedSeeds()
        // Running jobs that may no longer run stop first, which frees their slots.
        for job in jobs.values where job.status == .running {
            if let reason = blockReason(for: job, startedByOwner: startedNow.contains(job.id)) {
                suspend(job.id, reason)
            }
        }

        // Steps 2 and 3: block, and release what is no longer blocked.
        for job in orderedJobs() where (job.status == .queued || job.status == .waiting) && fileWork[job.id] == nil {
            let reason = holdReason(job.id) ?? blockReason(for: job, startedByOwner: startedNow.contains(job.id))
            if let reason {
                if job.status == .queued { setStatus(job.id, .waiting) }
                setActivity(job.id, JobActivity(waitReason: reason, retry: reason == .retry ? retryNotes[job.id] : nil))
            } else if job.status == .waiting {
                setStatus(job.id, .queued)
            }
        }

        // Steps 4 to 7: fill the free slots. There is no pre-emption.
        var occupied = jobs.values.count { $0.status == .running && $0.kind != .torrent && !startedNow.contains($0.id) }
        var torrentsRunning = activeTorrentDownloads
        let torrentLimits = TorrentLimits(settings)
        var starting: [Job.ID] = []
        for job in orderedJobs() where job.status == .queued && fileWork[job.id] == nil {
            if job.kind == .torrent {
                // Torrents wait long for peers, so they have limits of their own (spec/13 section 20.11).
                if !isForced(job) {
                    guard torrentsRunning < min(torrentLimits.downloads, torrentLimits.total) else { continue }
                    torrentsRunning += 1
                }
            } else if !startedNow.contains(job.id) {
                guard settings.maxRunningJobs <= 0 || occupied < settings.maxRunningJobs else { continue }
                occupied += 1
            }
            starting.append(job.id)
        }
        for id in starting {
            setStatus(id, .running)
            change(id) { if $0.startedAt == nil { $0.startedAt = Date.now.roundedToMilliseconds } }
        }
        // All are `running` before any is launched, so each sees the final connection share.
        for id in starting { launch(id) }
        startSeeds()
        trackSlowTorrents()
        applyEngineSettings()
        armTimers()
        updatePower()
    }

    /// Checkpoints and stops a running job, which then waits.
    private func suspend(_ id: Job.ID, _ reason: WaitReason) {
        guard let run = runs[id] else { return }
        stopRun(run, .pause)
        setStatus(id, .waiting)
        setActivity(id, JobActivity(waitReason: reason))
    }

    /// Step 8: a job's connection ceiling. An adaptive job may reach what the owner allows adaptive
    /// downloads; any job has its part of the total, when the total is capped.
    func connectionPolicy(for job: Job) -> ConnectionPolicy {
        var ceiling = job.connectionPolicy.maximum
        if case .adaptive = job.connectionPolicy { ceiling = min(max(settings.adaptiveMaximum, 1), ConnectionPolicy.maximumConnections) }
        let running = jobs.values.count { $0.status == .running && $0.kind != .torrent }
        if settings.maxTotalConnections > 0, running > 0 { ceiling = min(ceiling, max(1, settings.maxTotalConnections / running)) }
        return switch job.connectionPolicy {
        case .adaptive: .adaptive(max: ceiling)
        case .fixed: .fixed(ceiling)
        }
    }

    /// Sends the engine whatever limits and connection ceilings have changed.
    func applyEngineSettings() {
        guard isStarted, !isShutDown else { return }
        let limits = currentLimits()
        let share = torrentShare(of: limits.global)
        if limits != pushedLimits || share != pushedTorrentShare {
            pushedLimits = limits
            pushedTorrentShare = share
            let rest = limits.global.map { max(1, $0 - (share ?? 0)) }
            tellEngine { await $0.setLimits(global: rest, perJob: limits.perJob) }
            tellTorrents { await $0.setLimits(global: share.map { max(1, $0) }, perJob: limits.perJob) }
            summaryChanged()
        }
        for (id, run) in runs where run.phase == .downloading && run.backend.usesEngine {
            guard let job = jobs[id], job.status == .running else { continue }
            let policy = connectionPolicy(for: job)
            if pushedPolicies[id] != policy {
                pushedPolicies[id] = policy
                tellEngine { await $0.setConnectionPolicy(id, policy) }
            }
        }
    }

    func tellEngine(_ call: @escaping @Sendable (any Downloading) async -> Void) {
        let previous = engineChain
        engineChain = Task { [engine] in
            await previous?.value
            await call(engine)
        }
    }

    /// Priority descending, then manual order, then age.
    func orderedJobs() -> [Job] { Self.ordered(jobs.values) }

    func orderedJobs(_ ids: [Job.ID]) -> [Job] { Self.ordered(ids.compactMap { jobs[$0] }) }

    private static func ordered(_ jobs: some Sequence<Job>) -> [Job] {
        jobs.sorted { a, b in
            if a.priority != b.priority { return a.priority > b.priority }
            if a.queueIndex != b.queueIndex { return a.queueIndex < b.queueIndex }
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            return a.id.uuidString < b.id.uuidString
        }
    }
}
