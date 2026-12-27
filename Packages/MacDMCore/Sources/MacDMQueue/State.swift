import Foundation
import MacDMModels

// Changing jobs, persisting them, and telling subscribers.
extension QueueController {
    /// Applies `body`, then saves and publishes the job if it changed.
    func change(_ id: Job.ID, _ body: (inout Job) -> Void) {
        guard var job = jobs[id] else { return }
        body(&job)
        guard job != jobs[id] else { return }
        jobs[id] = job
        persist(job)
        emit(.jobChanged(job))
        summaryChanged()
    }

    func setStatus(_ id: Job.ID, _ status: JobStatus) {
        guard let job = jobs[id], job.status != status else { return }
        change(id) { $0.transition(to: status) }
        if status != .running {
            latestProgress[id] = nil
            pushedPolicies[id] = nil
        }
        if status == .paused || status == .completed || status == .failed { startedNow.remove(id) }
        if status != .waiting && status != .processing { setActivity(id, JobActivity()) }
    }

    func setActivity(_ id: Job.ID, _ activity: JobActivity) {
        let new = activity == JobActivity() ? nil : activity
        guard activities[id] != new else { return }
        activities[id] = new
        emit(.activity(id, activity))
        if activity.torrent != nil { measuredTorrent(id) }
    }

    func persist(_ job: Job) {
        let previous = storeChain
        storeChain = Task { [jobStore] in
            await previous?.value
            await jobStore.upsert(job)
        }
    }

    func unpersist(_ id: Job.ID) {
        let previous = storeChain
        storeChain = Task { [jobStore] in
            await previous?.value
            await jobStore.remove(id)
        }
    }

    func emit(_ event: QueueEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    func unsubscribe(_ key: UUID) {
        subscribers[key] = nil
    }

    // MARK: Summary (spec/04 section 7)

    static var summaryInterval: Duration { .milliseconds(250) }

    /// Publishes a summary now, or at the end of the current 250 ms if one was just sent.
    func summaryChanged() {
        guard !isShutDown else { return }
        guard summaryCooldown == nil else {
            summaryIsStale = true
            return
        }
        summaryIsStale = false
        emit(.summary(makeSummary()))
        summaryCooldown = Task { [clock] in
            do { try await clock.sleep(for: Self.summaryInterval) } catch { return }
            self.summaryCooldownEnded()
        }
    }

    private func summaryCooldownEnded() {
        summaryCooldown = nil
        if summaryIsStale { summaryChanged() }
        if pushedTorrentShare != nil { applyEngineSettings() }
    }

    func makeSummary() -> QueueSummary {
        var summary = QueueSummary(effectiveGlobalLimit: currentLimits().global)
        var received = 0.0
        var total = 0.0
        for job in jobs.values {
            switch job.status {
            case .running:
                summary.running += 1
                summary.totalBytesPerSecond += latestProgress[job.id]?.bytesPerSecond ?? 0
                if let size = latestProgress[job.id]?.total ?? job.totalBytes, size > 0 {
                    received += Double(min(max(job.receivedBytes, 0), size))
                    total += Double(size)
                }
            case .queued: summary.queued += 1
            case .waiting: summary.waiting += 1
            case .paused, .processing, .completed, .failed: break
            }
        }
        for activity in activities.values {
            guard let torrent = activity.torrent else { continue }
            summary.uploadBytesPerSecond += torrent.uploadBytesPerSecond
        }
        summary.seeding = seeds.count
        if total > 0 { summary.aggregateFraction = received / total }
        summary.nextScheduleChange = currentTimetable().nextChange
        return summary
    }
}
