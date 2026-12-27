import Foundation
import MacDMModels

/// When to announce to which tracker (spec/13 section 7). Pure: it gets the time and returns what to
/// do. Each tier is on its own schedule and uses its first tracker that works (BEP 12).
struct TrackerSchedule: Sendable {
    static let minimumInterval = Duration.seconds(60)
    private static let maximumInterval: Int64 = 86_400
    /// Between two scrapes of one tracker (spec/13 section 20.7).
    static let scrapeInterval = Duration.seconds(15 * 60)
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
        /// `completed` has been handed out and not answered. Trackers count downloads by it, so it is not
        /// said again unless it failed, even when the answer is never waited for.
        var completedOnItsWay = false
        func mustSayCompleted(_ isDue: Bool) -> Bool { isDue && !completedSent && !completedOnItsWay }
        var peersReturned = 0
        var seeds: Int?
        var leechers: Int?
        var completed: Int?
        var lastAnswer: Duration?
        var nextScrape = Duration.zero
        var isScraping = false
        /// Never contacted; only shown.
        var isRefused = false

        init(_ address: String) {
            self.address = address
            host = URLComponents(string: address)?.host ?? "?"
        }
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

        var usable: Int { entries.count { !$0.isRefused } }

        /// The first that may be used, from `position` on and then from the start.
        func firstUsable(from position: Int) -> Int {
            let order = Array(entries.indices[position...]) + Array(entries.indices[..<position])
            return order.first { !entries[$0].isRefused } ?? 0
        }
    }

    static let refusal = "Not contacted: it is on this Mac or the local network, and the torrent came from elsewhere."

    private var tiers: [Tier]
    /// Set when the download completes while running. Not for torrents that were complete before.
    private var completedIsDue = false
    private let refusesNearby: Bool
    /// Entered by the owner.
    private(set) var own: Set<String>

    init(_ trackers: [[String]], own: [String] = [], refusesNearby: Bool = false, shuffle: (inout [String]) -> Void = { $0.shuffle() }) {
        tiers = []
        self.own = Set(own)
        self.refusesNearby = refusesNearby
        merge(trackers, now: .zero, shuffle: shuffle)
    }

    var isEmpty: Bool { tiers.isEmpty }
    var addresses: [[String]] { tiers.map { $0.entries.map(\.address) } }

    /// Adds trackers that are not known yet, as further tiers.
    mutating func merge(_ trackers: [[String]], now: Duration, shuffle: (inout [String]) -> Void = { $0.shuffle() }) {
        let known = Set(tiers.flatMap { $0.entries.map(\.address) })
        for var addresses in Metainfo.cleanTiers(trackers).map({ $0.filter { !known.contains($0) } }) where !addresses.isEmpty {
            shuffle(&addresses)
            tiers.append(Tier(entries: addresses.map(Entry.init), next: now))
        }
        judge()
    }

    // MARK: Addresses nearby

    private static func isNearby(_ address: String) -> Bool { URL(string: address)?.isNearby ?? true }

    /// Whether the torrent belongs to the local network: all trackers it came with are there.
    private var isLocal: Bool {
        let foreign = tiers.flatMap { $0.entries.map(\.address) }.filter { !own.contains($0) }
        return !foreign.isEmpty && foreign.allSatisfy(Self.isNearby)
    }

    /// Whoever made a torrent must not make MacDM ask services that only the owner's network can reach.
    func isRefused(webSeed address: String) -> Bool { refusesNearby && Self.isNearby(address) && !isLocal }

    /// After each change of the list.
    private mutating func judge() {
        guard refusesNearby else { return }
        let isLocal = isLocal
        for index in tiers.indices {
            for position in tiers[index].entries.indices {
                let address = tiers[index].entries[position].address
                tiers[index].entries[position].isRefused = !isLocal && !own.contains(address) && Self.isNearby(address)
            }
            tiers[index].current = tiers[index].firstUsable(from: tiers[index].current)
        }
    }

    private func place(of address: String) -> (tier: Int, entry: Int)? {
        for (index, tier) in tiers.enumerated() { if let entry = tier.entries.firstIndex(where: { $0.address == address }) { return (index, entry) } }
        return nil
    }

    func contains(_ address: String) -> Bool { place(of: address) != nil }

    /// The owner's list takes the place of ours, in the order given. What is known about trackers that
    /// stay is kept. Returns what those that go must still hear.
    mutating func replace(_ addresses: [[String]], own: [String] = [], now: Duration) -> [Announce] {
        self.own = Set(own)
        let old = tiers
        let entries = Dictionary(old.flatMap(\.entries).map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
        let active = Dictionary(old.map { ($0.entries[$0.current].address, $0) }, uniquingKeysWith: { first, _ in first })
        tiers = addresses.map { addresses in
            var tier = Tier(entries: addresses.map { entries[$0] ?? Entry($0) }, next: now)
            // A tier whose tracker in use is here goes on with its timetable.
            guard let position = addresses.firstIndex(where: { active[$0] != nil }), let before = active[addresses[position]] else { return tier }
            tier.isAnnouncing = before.isAnnouncing
            tier.mustRepeat = before.mustRepeat
            tier.failedRounds = before.failedRounds
            tier.next = before.next
            tier.earliest = before.earliest
            // The next announce starts with the owner's first choice; at once, if that one is new.
            tier.current = before.isAnnouncing ? position : 0
            if !before.isAnnouncing, entries[addresses[0]] == nil { tier.next = now }
            return tier
        }
        judge()
        let kept = Set(addresses.joined())
        return old.enumerated().flatMap { index, tier in
            tier.entries.filter { $0.isStarted && !$0.isRefused && !kept.contains($0.address) }.map { Announce(tier: index, address: $0.address, event: .stopped) }
        }
    }

    // MARK: Scraping

    /// Trackers to ask for their numbers now, a few at a time. Each must be followed by `scraped`.
    mutating func dueScrapes(_ now: Duration) -> [String] {
        var result: [String] = []
        for index in tiers.indices {
            for position in tiers[index].entries.indices where result.count < 4 {
                let entry = tiers[index].entries[position]
                guard !entry.isScraping, !entry.isRefused, entry.nextScrape <= now, Scrape.isPossible(entry.address) else { continue }
                tiers[index].entries[position].isScraping = true
                result.append(entry.address)
            }
        }
        return result
    }

    /// `response` nil: it failed. That says nothing about announces, so it is not shown.
    mutating func scraped(_ address: String, _ response: ScrapeResponse?, now: Duration) {
        guard let (tier, position) = place(of: address) else { return }
        var entry = tiers[tier].entries[position]
        entry.isScraping = false
        entry.nextScrape = now + max(Self.scrapeInterval, clamp(response?.minimumInterval ?? 0))
        if let counts = response?.combined {
            entry.seeds = counts.seeds ?? entry.seeds
            entry.leechers = counts.leechers ?? entry.leechers
            entry.completed = counts.completed ?? entry.completed
        }
        tiers[tier].entries[position] = entry
    }

    // MARK: Announcing

    /// Announces to make now. Each must be followed by `succeeded` or `failed`.
    mutating func due(_ now: Duration) -> [Announce] {
        var result: [Announce] = []
        for index in tiers.indices where !tiers[index].isAnnouncing && tiers[index].next <= now && tiers[index].usable > 0 {
            tiers[index].isAnnouncing = true
            let entry = tiers[index].entries[tiers[index].current]
            let event: AnnounceEvent = !entry.isStarted ? .started : entry.mustSayCompleted(completedIsDue) ? .completed : .none
            if event == .completed { tiers[index].entries[tiers[index].current].completedOnItsWay = true }
            result.append(Announce(tier: index, address: entry.address, event: event))
        }
        return result
    }

    mutating func succeeded(_ announce: Announce, _ response: AnnounceResponse, now: Duration) {
        // The list may have changed meanwhile.
        guard let (index, position) = place(of: announce.address) else { return }
        var tier = tiers[index]
        defer { tiers[index] = tier }
        tier.isAnnouncing = false
        tier.triedThisRound = 0
        tier.failedRounds = 0
        var entry = tier.entries.remove(at: position)
        entry.hasAnswered = true
        entry.lastError = nil
        entry.lastAnswer = now
        entry.peersReturned = response.peers.count
        entry.seeds = response.seeds ?? entry.seeds
        entry.leechers = response.leechers ?? entry.leechers
        if announce.event == .started { entry.isStarted = true }
        if announce.event == .completed {
            entry.completedSent = true
            entry.completedOnItsWay = false
        }
        // The one that works is asked first from now on.
        tier.entries.insert(entry, at: 0)
        tier.current = tier.firstUsable(from: 0)
        let minimum = clamp(response.minimumInterval ?? 0)
        tier.next = now + max(clamp(response.interval), minimum)
        tier.earliest = now + minimum
        if tier.mustRepeat {
            tier.mustRepeat = false
            tier.next = tier.earliest
        }
        // Completed while `started` was on its way.
        if entry.mustSayCompleted(completedIsDue) { tier.next = now }
    }

    mutating func failed(_ announce: Announce, _ message: String, now: Duration) {
        guard let (index, position) = place(of: announce.address) else { return }
        var tier = tiers[index]
        tier.isAnnouncing = false
        // The next attempt says the new port anyway.
        tier.mustRepeat = false
        tier.entries[position].lastError = message
        if announce.event == .completed { tier.entries[position].completedOnItsWay = false }
        tier.triedThisRound += 1
        tier.current = tier.firstUsable(from: (position + 1) % tier.entries.count)
        if tier.triedThisRound < tier.usable {
            tier.next = now
        } else {
            tier.triedThisRound = 0
            tier.next = now + Self.backOff[min(tier.failedRounds, Self.backOff.count - 1)]
            tier.failedRounds += 1
        }
        tiers[index] = tier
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
            for entry in tier.entries where entry.isStarted && !entry.isRefused {
                let events: [AnnounceEvent] = entry.mustSayCompleted(completedIsDue) ? [.completed, .stopped] : [.stopped]
                result.append(events.map { Announce(tier: index, address: entry.address, event: $0) })
            }
            for position in tier.entries.indices { tiers[index].entries[position].isStarted = false }
        }
        return result
    }

    func rows(_ now: Duration) -> [TorrentProgress.TrackerRow] {
        tiers.enumerated().flatMap { index, tier in
            tier.entries.enumerated().map { position, entry in
                let isCurrent = position == tier.current && !entry.isRefused
                let status: TorrentProgress.TrackerRow.Status =
                    if entry.isRefused { .failed(Self.refusal) }
                    else if isCurrent && tier.isAnnouncing { .announcing }
                    else if let error = entry.lastError { .failed(error) }
                    else if entry.hasAnswered { .working }
                    else { .notContacted }
                return TorrentProgress.TrackerRow(
                    host: entry.host, tier: index, status: status,
                    nextAnnounce: isCurrent && !tier.isAnnouncing ? max(.zero, tier.next - now) : nil,
                    lastAnnounce: entry.lastAnswer.map { now - $0 }, peersReturned: entry.peersReturned,
                    seeds: entry.seeds, leechers: entry.leechers, completed: entry.completed)
            }
        }
    }
}
