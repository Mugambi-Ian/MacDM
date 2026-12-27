import Foundation
import MacDMModels

/// Why the engine paused a job for the disk, and so what has to happen before it is tried again.
enum DiskHold: Equatable {
    case full(needed: Int64, freeAtPause: Int64?)
    case volumeUnavailable
    /// Nothing can tell when this is over, short of the volume being mounted again.
    case error
}

// Schedule, network, disk, and power (spec/04 sections 3 to 6).
extension QueueController {
    static var networkDebounce: Duration { .seconds(2) }
    static var networkGrace: Duration { .seconds(30) }
    static var holdPollInterval: Duration { .seconds(30) }
    /// Free space wanted beyond what a job still needs.
    static var spareBytes: Int64 { 100_000_000 }

    // MARK: Monitoring

    func monitor(network updates: AsyncStream<NetworkState>, events: AsyncStream<SystemEvent>) {
        monitors = [
            Task { [weak self] in
                for await state in updates { await self?.networkUpdated(state) }
            },
            Task { [weak self] in
                for await event in events { await self?.systemEvent(event) }
            },
        ]
    }

    func stopMonitoring() {
        for task in monitors { task.cancel() }
        monitors = []
        networkDebounceTimer?.cancel()
        networkDebounceTimer = nil
        networkGraceTimer?.cancel()
        networkGraceTimer = nil
        holdPoll?.cancel()
        holdPoll = nil
        boundaryTimer?.task.cancel()
        boundaryTimer = nil
        expiryTimer?.task.cancel()
        expiryTimer = nil
        slowTimer?.task.cancel()
        slowTimer = nil
    }

    /// Calls `fire` after `duration`. The deadline is fixed now, not when the task first runs.
    /// `fire` must ignore a cancelled task.
    func timer(after duration: Duration,
                       _ fire: @escaping @Sendable (isolated QueueController) -> Void) -> Task<Void, Never> {
        let sleep = clock.sleeper(for: duration)
        return Task { [weak self] in
            do { try await sleep() } catch { return }
            guard let self else { return }
            await fire(self)
        }
    }

    // MARK: Schedule

    func currentTimetable() -> Timetable {
        let now = environment.now()
        if let timetable, timetable.covers(now) { return timetable }
        let new = Timetable(schedule: settings.scheduleWindows, bandwidth: settings.bandwidthWindows,
                            at: now, calendar: environment.calendar())
        timetable = new
        return new
    }

    /// Works everything out again: the clock, the time zone, or the settings changed, or the Mac woke.
    func refreshSchedule() {
        timetable = nil
        removeExpired()
        boundaryTimer?.task.cancel()
        boundaryTimer = nil
        reschedule()
        summaryChanged()
    }

    private func armBoundaryTimer() {
        let next = currentTimetable().nextBoundary
        guard boundaryTimer?.date != next else { return }
        boundaryTimer?.task.cancel()
        boundaryTimer = nil
        guard let next else { return }
        let delay = max(next.timeIntervalSince(environment.now()), 0.05)
        boundaryTimer = (next, timer(after: .seconds(delay)) { $0.boundaryReached() })
    }

    private func boundaryReached() {
        guard !Task.isCancelled, !isShutDown else { return }
        boundaryTimer = nil
        refreshSchedule()
    }

    // MARK: Removing old completed downloads (spec/02 `removeCompletedAfterDays`)

    /// Takes completed downloads off the list once they are old enough. Their files stay.
    func removeExpired() {
        guard isStarted, !isShutDown else { return }
        let now = environment.now()
        let expired = jobs.values.filter { job in expiry(of: job).map { $0 <= now } ?? false }
        for job in expired { drop(job, deletePartFile: false) }
        guard !expired.isEmpty else { return }
        for directory in Set(expired.map(\.destinationDirectory)) { assignArchiveSets(in: directory) }
        summaryChanged()
    }

    private func expiry(of job: Job) -> Date? {
        guard settings.removeCompletedAfterDays > 0, job.status == .completed, !wantsSeeding(job),
              let completed = job.completedAt else { return nil }
        return completed.addingTimeInterval(Double(settings.removeCompletedAfterDays) * 86_400)
    }

    private func armExpiryTimer() {
        let next = settings.removeCompletedAfterDays > 0 ? jobs.values.compactMap(expiry).min() : nil
        guard expiryTimer?.date != next else { return }
        expiryTimer?.task.cancel()
        expiryTimer = nil
        guard let next else { return }
        let delay = max(next.timeIntervalSince(environment.now()), 0.05)
        expiryTimer = (next, timer(after: .seconds(delay)) { $0.expiryReached() })
    }

    private func expiryReached() {
        guard !Task.isCancelled, !isShutDown else { return }
        expiryTimer = nil
        removeExpired()
        armExpiryTimer()
    }

    // MARK: System events

    func systemEvent(_ event: SystemEvent) {
        guard isStarted, !isShutDown else { return }
        switch event {
        case .willSleep:
            tellTorrents { await $0.checkpoint() }
            tellEngine { await $0.checkpointAll() }
            Task { [media] in await media.checkpoint() }
            let previous = storeChain
            storeChain = Task { [jobStore] in
                await previous?.value
                try? await jobStore.flush()
            }
        case .didWake:
            tellEngine { await $0.resetStallTimers() }
            tellTorrents { await $0.networkDidChange() }
            seedHolds = []
            // Time asleep counts no more against the network than against a download.
            if networkGraceTimer != nil { startNetworkGrace() }
            refreshSchedule()
        case .clockChanged:
            refreshSchedule()
        case .timeZoneChanged:
            NSTimeZone.resetSystemTimeZone()
            refreshSchedule()
        case .volumesChanged:
            seedHolds = []
            for (id, hold) in diskHolds where hold == .volumeUnavailable || hold == .error {
                if let job = jobs[id], system.volumeAvailable(job.destinationDirectory) { releaseHold(id) }
            }
            reschedule()
        }
    }

    // MARK: Network

    /// Takes a new path state into use once it has lasted 2 s. A lost path also starts the 30 s
    /// that running jobs are left alone.
    func networkUpdated(_ state: NetworkState) {
        guard !isShutDown else { return }
        rawNetwork = state
        if !state.satisfied, networkGraceTimer == nil, !networkGraceExpired { startNetworkGrace() }
        if state == network {
            // It went back before the change was taken into use.
            networkDebounceTimer?.cancel()
            networkDebounceTimer = nil
            pendingNetwork = nil
            if state.satisfied { endNetworkGrace() }
        } else if state != pendingNetwork {
            pendingNetwork = state
            networkDebounceTimer?.cancel()
            networkDebounceTimer = timer(after: Self.networkDebounce) { $0.applyPendingNetwork() }
        }
    }

    private func applyPendingNetwork() {
        guard !Task.isCancelled, !isShutDown, let state = pendingNetwork else { return }
        networkDebounceTimer = nil
        pendingNetwork = nil
        let wasSatisfied = network.satisfied
        network = state
        tellTorrents { await $0.networkDidChange() }
        seedHolds = []
        if state.satisfied {
            endNetworkGrace()
            if !wasSatisfied {
                for (id, reason) in engineHolds where reason == .network { releaseHold(id) }
            }
        }
        reschedule()
        summaryChanged()
    }

    private func startNetworkGrace() {
        networkGraceTimer?.cancel()
        networkGraceTimer = timer(after: Self.networkGrace) { $0.networkGraceEnded() }
    }

    private func endNetworkGrace() {
        networkGraceTimer?.cancel()
        networkGraceTimer = nil
        networkGraceExpired = false
    }

    private func networkGraceEnded() {
        guard !Task.isCancelled, !isShutDown else { return }
        networkGraceTimer = nil
        // Back already, only not yet for 2 s.
        guard !rawNetwork.satisfied else { return }
        // The loss has lasted longer than the debounce, whichever timer happened to run first.
        networkDebounceTimer?.cancel()
        networkDebounceTimer = nil
        pendingNetwork = nil
        network = rawNetwork
        networkGraceExpired = true
        reschedule()
    }

    // MARK: Holds

    /// The engine paused a job by itself; it waits until the cause is gone.
    func hold(_ id: Job.ID, because reason: PauseReason) {
        var disk: DiskHold?
        switch reason {
        case .networkUnavailable:
            break
        case .volumeUnavailable:
            disk = .volumeUnavailable
        case .diskFull(let needed, let available):
            disk = .full(needed: needed, freeAtPause: freeSpace(for: id) ?? available)
        case .diskError(let code):
            disk = code == ENOSPC || code == EDQUOT ? .full(needed: 0, freeAtPause: freeSpace(for: id)) : .error
        }
        engineHolds[id] = disk == nil ? .network : .disk
        diskHolds[id] = disk
    }

    private func freeSpace(for id: Job.ID) -> Int64? {
        jobs[id].flatMap { system.freeSpace($0.destinationDirectory) }
    }

    private func releaseHold(_ id: Job.ID) {
        engineHolds[id] = nil
        diskHolds[id] = nil
    }

    /// Whether a disk-full hold can be lifted: space has been freed, and there is enough of it.
    private func hasRoom(for job: Job, needed: Int64, freeAtPause: Int64?) -> Bool {
        guard system.volumeAvailable(job.destinationDirectory),
              let free = system.freeSpace(job.destinationDirectory) else { return false }
        let remaining = job.totalBytes.map { max($0 - max(job.receivedBytes, 0), 0) } ?? max(needed, 0)
        let (wanted, overflow) = remaining.addingReportingOverflow(Self.spareBytes)
        return !overflow && free > wanted && freeAtPause.map { free > $0 } ?? true
    }

    private var needsHoldPoll: Bool {
        engineHolds.contains { id, reason in
            if reason == .network { return network.satisfied }
            return switch diskHolds[id] {
            // The disk may be back before the engine has reported it gone.
            case .full, .volumeUnavailable: true
            case .error, nil: false
            }
        }
    }

    private func armHoldPoll() {
        // Holds the owner has lifted or removed.
        diskHolds = diskHolds.filter { engineHolds[$0.key] == .disk }
        if !needsHoldPoll {
            holdPoll?.cancel()
            holdPoll = nil
        } else if holdPoll == nil {
            holdPoll = timer(after: Self.holdPollInterval) { $0.pollHolds() }
        }
    }

    private func pollHolds() {
        guard !Task.isCancelled, !isShutDown else { return }
        holdPoll = nil
        for (id, reason) in engineHolds {
            guard let job = jobs[id] else { continue }
            if reason == .network {
                // The engine gave up although the path looks fine.
                if network.satisfied, rawNetwork.satisfied { releaseHold(id) }
            } else if diskHolds[id] == .volumeUnavailable {
                if system.volumeAvailable(job.destinationDirectory) { releaseHold(id) }
            } else if case .full(let needed, let freeAtPause) = diskHolds[id],
                      hasRoom(for: job, needed: needed, freeAtPause: freeAtPause) {
                releaseHold(id)
            }
        }
        reschedule()
    }

    // MARK: After every scheduling pass

    func armTimers() {
        armBoundaryTimer()
        armExpiryTimer()
        armHoldPoll()
    }

    func updatePower() {
        let busy = jobs.values.contains { $0.status == .running || $0.status == .processing }
        environment.sleep.setSleepPrevented(!isShutDown && busy && settings.preventSleepWhileDownloading)
    }
}

extension Clock {
    /// A sleep whose deadline is counted from this call.
    fileprivate func sleeper(for duration: Duration) -> @Sendable () async throws -> Void {
        let deadline = now.advanced(by: duration)
        return { try await self.sleep(until: deadline, tolerance: nil) }
    }
}
