import Foundation
import MacDMModels

/// How many torrents may be active, from the settings (spec/13 section 20.11).
struct TorrentLimits: Equatable {
    var downloads: Int
    var seeds: Int
    var total: Int

    init(_ settings: Settings) {
        // 0: no limit.
        func limit(_ value: Int) -> Int { value > 0 ? value : .max }
        downloads = limit(settings.torrentMaxActiveDownloads)
        seeds = limit(settings.torrentMaxActiveSeeds)
        total = limit(settings.torrentMaxActive)
    }
}

/// Finds out which torrents hardly move anything: under 2 KiB/s, both directions together, for 60 s.
struct SlowTorrents {
    static let rate = 2_048.0
    static let time: TimeInterval = 60

    /// Since when each active torrent has been below the rate. nil: it is not.
    private var since: [Job.ID: Date?] = [:]

    func isSlow(_ id: Job.ID, _ now: Date) -> Bool {
        since[id].flatMap(\.self).map { now.timeIntervalSince($0) >= Self.time } ?? false
    }

    /// When the next one becomes slow.
    func next(_ now: Date) -> Date? {
        since.values.compactMap(\.self).map { $0.addingTimeInterval(Self.time) }.filter { $0 > now }.min()
    }

    /// Torrents that were not active before begin their 60 s now.
    mutating func track(_ active: Set<Job.ID>, _ now: Date) {
        since = since.filter { active.contains($0.key) }
        for id in active where since[id] == nil { since.updateValue(now, forKey: id) }
    }

    /// True when the torrent was slow until now.
    mutating func measured(_ id: Job.ID, _ bytesPerSecond: Double, _ now: Date) -> Bool {
        guard let before = since[id] else { return false }
        guard bytesPerSecond >= Self.rate else {
            if before == nil { since.updateValue(now, forKey: id) }
            return false
        }
        let wasSlow = isSlow(id, now)
        since.updateValue(nil, forKey: id)
        return wasSlow
    }
}

extension QueueController {
    /// Runs whatever the limits say: "Force Start", or "Start Now" for this once.
    func isForced(_ job: Job) -> Bool { job.torrent?.options.isForced == true || startedNow.contains(job.id) }

    /// Whether an active torrent takes one of the places.
    func countsAsActive(_ id: Job.ID) -> Bool {
        guard let job = jobs[id], !isForced(job) else { return false }
        return !(settings.torrentIgnoreSlow && slowTorrents.isSlow(id, environment.now()))
    }

    /// A download whose files are being moved keeps its place.
    var activeTorrentDownloads: Int {
        jobs.values.count { $0.kind == .torrent && ($0.status == .running || $0.status == .queued && fileWork[$0.id]?.keepsPlace == true) && countsAsActive($0.id) }
    }
    private var activeSeeds: [Job.ID] { seeds.filter { !$0.value.isCheckOnly && countsAsActive($0.key) }.map(\.key) }

    /// Part of every scheduling pass. A download comes before a seed: when there is no place left for
    /// both, seeds go back to waiting, the last in the list first.
    func startSeeds() {
        guard torrents != nil else { return }
        let limits = TorrentLimits(settings)
        let allowed = max(0, min(limits.seeds, limits.total - activeTorrentDownloads))
        let ordered = orderedJobs()
        var active = Set(activeSeeds)
        if active.count > allowed {
            for job in ordered.reversed() where active.count > allowed && active.contains(job.id) {
                active.remove(job.id)
                stopSeed(job.id)
            }
        }
        for job in ordered where seeds[job.id] == nil && fileWork[job.id] == nil {
            guard wantsSeeding(job), !seedHolds.contains(job.id), blockReason(for: job, startedByOwner: false) == nil else {
                if job.status == .completed, activities[job.id]?.torrent != nil { setActivity(job.id, JobActivity()) }
                continue
            }
            if !isForced(job) {
                guard active.count < allowed else {
                    setActivity(job.id, JobActivity(torrent: TorrentActivity(phase: .seeding, isQueuedForSeeding: true)))
                    continue
                }
                active.insert(job.id)
            }
            startSeed(job.id, checkOnly: false)
        }
    }

    /// "Force Start", or back to normal. Also starts a torrent that is paused, has failed, or no longer
    /// seeds. Pausing it, or stopping its seeding, ends it.
    public func forceStart(_ ids: [Job.ID], _ isForced: Bool = true) async {
        guard !isShutDown else { return }
        var seeding: [Job.ID] = []
        for id in ids {
            guard let job = jobs[id], job.torrent != nil else { continue }
            change(id) { $0.torrent?.options.isForced = isForced }
            guard isForced else { continue }
            if job.status == .completed { seeding.append(id) } else { requeue(id) }
        }
        if seeding.isEmpty { reschedule() } else { await setSeeding(seeding, active: true) }
        await settle()
    }

    // MARK: Slow torrents

    /// After every scheduling pass.
    func trackSlowTorrents() {
        let now = environment.now()
        var active = Set(seeds.filter { !$0.value.isCheckOnly }.keys)
        for job in jobs.values where job.status == .running && job.kind == .torrent { active.insert(job.id) }
        slowTorrents.track(active, now)
        let next = settings.torrentIgnoreSlow ? slowTorrents.next(now) : nil
        guard slowTimer?.date != next else { return }
        slowTimer?.task.cancel()
        slowTimer = nil
        guard let next else { return }
        slowTimer = (next, timer(after: .seconds(max(next.timeIntervalSince(now), 0.05))) { $0.torrentBecameSlow() })
    }

    private func torrentBecameSlow() {
        guard !Task.isCancelled, !isShutDown else { return }
        slowTimer = nil
        // Its place is free now.
        reschedule()
    }

    func measuredTorrent(_ id: Job.ID) {
        let upload = activities[id]?.torrent?.uploadBytesPerSecond ?? 0
        let download = latestProgress[id]?.bytesPerSecond ?? 0
        // Nothing that runs is stopped for it, but the next one in line has to wait longer.
        if slowTorrents.measured(id, upload + download, environment.now()) { trackSlowTorrents() }
    }
}
