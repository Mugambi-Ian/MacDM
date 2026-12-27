import Foundation
import MacDMModels

/// When to announce to which tracker (spec/13 section 7). Pure: it gets the time and returns what to
/// do. Each tier is on its own schedule and uses its first tracker that works (BEP 12).
struct TrackerSchedule: Sendable {
    static let minimumInterval = Duration.seconds(60)
    private static let maximumInterval: Int64 = 86_400
    static let backOff: [Duration] = [1, 2, 5, 15, 30].map { .seconds($0 * 60) }

    struct Announce: Sendable, Equatable {
        var tier: Int
        var address: String
        var event: AnnounceEvent
    }

    private struct Entry {
        let address: String
        let host: String
        var lastError: String?
        var hasAnswered = false
        /// `started` was accepted, so the tracker expects `stopped`.
        var isStarted = false
        /// `completed` was accepted, or was never due.
        var completedSent = false
        var peersReturned = 0
        var seeds: Int?
        var leechers: Int?
        var lastAnswer: Duration?
    }

    private struct Tier {
        var entries: [Entry]
        /// Position in `entries`.
        var current = 0
        var triedThisRound = 0
        var failedRounds = 0
        var isAnnouncing = false
        /// The port changed while an announce was on its way.
        var mustRepeat = false
        var next = Duration.zero
        /// Not before this, even when the owner asks.
        var earliest = Duration.zero
    }

    private var tiers: [Tier]
    /// Set when the download completes while running. Not for torrents that were complete before.
    private var completedIsDue = false

    init(_ trackers: [[String]], shuffle: (inout [String]) -> Void = { $0.shuffle() }) {
        tiers = []
        merge(trackers, now: .zero, shuffle: shuffle)
    }

    var isEmpty: Bool { tiers.isEmpty }
    var addresses: [[String]] { tiers.map { $0.entries.map(\.address) } }

    /// Adds trackers that are not known yet, as further tiers.
    mutating func merge(_ trackers: [[String]], now: Duration, shuffle: (inout [String]) -> Void = { $0.shuffle() }) {
        let known = Set(tiers.flatMap { $0.entries.map(\.address) })
        for var addresses in Metainfo.cleanTiers(trackers).map({ $0.filter { !known.contains($0) } }) where !addresses.isEmpty {
            shuffle(&addresses)
            tiers.append(Tier(entries: addresses.map { Entry(address: $0, host: URLComponents(string: $0)?.host ?? "?") }, next: now))
        }
    }

    /// Announces to make now. Each must be followed by `succeeded` or `failed`.
    mutating func due(_ now: Duration) -> [Announce] {
        var result: [Announce] = []
        for index in tiers.indices where !tiers[index].isAnnouncing && tiers[index].next <= now {
            tiers[index].isAnnouncing = true
            let entry = tiers[index].entries[tiers[index].current]
            let event: AnnounceEvent = !entry.isStarted ? .started : completedIsDue && !entry.completedSent ? .completed : .none
            result.append(Announce(tier: index, address: entry.address, event: event))
        }
        return result
    }

    mutating func succeeded(_ announce: Announce, _ response: AnnounceResponse, now: Duration) {
        guard tiers.indices.contains(announce.tier) else { return }
        var tier = tiers[announce.tier]
        defer { tiers[announce.tier] = tier }
        tier.isAnnouncing = false
        tier.triedThisRound = 0
        tier.failedRounds = 0
        var entry = tier.entries.remove(at: tier.current)
        entry.hasAnswered = true
        entry.lastError = nil
        entry.lastAnswer = now
        entry.peersReturned = response.peers.count
        entry.seeds = response.seeds ?? entry.seeds
        entry.leechers = response.leechers ?? entry.leechers
        if announce.event == .started { entry.isStarted = true }
        if announce.event == .completed { entry.completedSent = true }
        // The one that works is asked first from now on.
        tier.entries.insert(entry, at: 0)
        tier.current = 0
        let minimum = clamp(response.minimumInterval ?? 0)
        tier.next = now + max(clamp(response.interval), minimum)
        tier.earliest = now + minimum
        if tier.mustRepeat {
            tier.mustRepeat = false
            tier.next = tier.earliest
        }
        // Completed while `started` was on its way.
        if completedIsDue, !entry.completedSent { tier.next = now }
    }

    mutating func failed(_ announce: Announce, _ message: String, now: Duration) {
        guard tiers.indices.contains(announce.tier) else { return }
        var tier = tiers[announce.tier]
        tier.isAnnouncing = false
        // The next attempt says the new port anyway.
        tier.mustRepeat = false
        tier.entries[tier.current].lastError = message
        tier.triedThisRound += 1
        tier.current = (tier.current + 1) % tier.entries.count
        if tier.triedThisRound < tier.entries.count {
            tier.next = now
        } else {
            tier.triedThisRound = 0
            tier.next = now + Self.backOff[min(tier.failedRounds, Self.backOff.count - 1)]
            tier.failedRounds += 1
        }
        tiers[announce.tier] = tier
    }

    private func clamp(_ seconds: Int64) -> Duration { max(Self.minimumInterval, .seconds(min(max(seconds, 0), Self.maximumInterval))) }

    /// The owner asks for more peers: as soon as the trackers allow, and at once where they fail.
    mutating func announceSoon(_ now: Duration) {
        for index in tiers.indices { tiers[index].next = max(now, tiers[index].failedRounds > 0 ? now : tiers[index].earliest) }
    }

    /// Tells those that know the old port, as soon as they allow.
    mutating func portChanged(_ now: Duration) {
        for index in tiers.indices {
            if tiers[index].isAnnouncing { tiers[index].mustRepeat = true }
            else if tiers[index].failedRounds == 0 { tiers[index].next = max(now, tiers[index].earliest) }
        }
    }

    mutating func downloadCompleted(_ now: Duration) {
        completedIsDue = true
        for index in tiers.indices where tiers[index].failedRounds == 0 { tiers[index].next = min(tiers[index].next, now) }
    }

    /// What each tracker that knows about this torrent must still hear, in order; `stopped` is last.
    mutating func stop() -> [[Announce]] {
        var result: [[Announce]] = []
        for (index, tier) in tiers.enumerated() {
            for entry in tier.entries where entry.isStarted {
                let events: [AnnounceEvent] = completedIsDue && !entry.completedSent ? [.completed, .stopped] : [.stopped]
                result.append(events.map { Announce(tier: index, address: entry.address, event: $0) })
            }
            for position in tier.entries.indices { tiers[index].entries[position].isStarted = false }
        }
        return result
    }

    func rows(_ now: Duration) -> [TorrentProgress.TrackerRow] {
        tiers.enumerated().flatMap { index, tier in
            tier.entries.enumerated().map { position, entry in
                let isCurrent = position == tier.current
                let status: TorrentProgress.TrackerRow.Status =
                    if isCurrent && tier.isAnnouncing { .announcing }
                    else if let error = entry.lastError { .failed(error) }
                    else if entry.hasAnswered { .working }
                    else { .notContacted }
                return TorrentProgress.TrackerRow(
                    host: entry.host, tier: index, status: status,
                    nextAnnounce: isCurrent && !tier.isAnnouncing ? max(.zero, tier.next - now) : nil,
                    lastAnnounce: entry.lastAnswer.map { now - $0 }, peersReturned: entry.peersReturned,
                    seeds: entry.seeds, leechers: entry.leechers)
            }
        }
    }
}
