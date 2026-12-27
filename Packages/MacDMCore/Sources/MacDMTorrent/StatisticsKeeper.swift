import Foundation
import MacDMModels
import MacDMStore
import Synchronization

/// Counts for all sessions, from any queue. `torrent-stats.json` is written once a minute at most.
final class StatisticsKeeper: Sendable {
    static let saveInterval = Duration.seconds(60)

    private struct Stored: Codable {
        var version = 1
        var totals: TorrentStatistics.Totals
        var since: Date
    }

    private struct State {
        var statistics: TorrentStatistics
        var active = 0
        var activeSince = Duration.zero
        var saving: Task<Void, Never>?
        var isLoaded = false
    }

    private let file: URL
    private let time: TimeSource
    private let now: @Sendable () -> Date
    private let state: Mutex<State>
    /// One write at a time, and the last one wins.
    private let writer = DispatchQueue(label: "local.macdm.torrent.statistics", qos: .utility)

    init(paths: AppPaths, time: TimeSource, now: @escaping @Sendable () -> Date) {
        file = paths.dataDirectory.appending(path: "torrent-stats.json", directoryHint: .notDirectory)
        self.time = time
        self.now = now
        state = Mutex(State(statistics: TorrentStatistics(since: now())))
        writer.async { [self] in load() }
    }

    private func load() {
        let stored = (try? Data(contentsOf: file)).flatMap { $0.count < 65_536 ? try? JSONDecoder().decode(Stored.self, from: $0) : nil }
        state.withLock { state in
            defer { state.isLoaded = true }
            guard let stored else { return }
            // What was counted while the file was being read is added to it.
            state.statistics.allTime = Self.sum(stored.totals, state.statistics.allTime)
            state.statistics.since = stored.since
        }
    }

    /// Whatever the file says, nothing overflows or runs backwards.
    private static func sum(_ a: TorrentStatistics.Totals, _ b: TorrentStatistics.Totals) -> TorrentStatistics.Totals {
        func add<Number: FixedWidthInteger>(_ a: Number, _ b: Number) -> Number {
            let (sum, isOver) = max(0, a).addingReportingOverflow(max(0, b))
            return isOver ? .max : sum
        }
        var result = TorrentStatistics.Totals()
        result.downloadedBytes = add(a.downloadedBytes, b.downloadedBytes)
        result.uploadedBytes = add(a.uploadedBytes, b.uploadedBytes)
        result.activeSeconds = (a.activeSeconds.isFinite ? max(0, a.activeSeconds) : 0) + b.activeSeconds
        result.added = add(a.added, b.added)
        result.completed = add(a.completed, b.completed)
        return result
    }

    private func count(_ change: (inout TorrentStatistics.Totals) -> Void) {
        var delta = TorrentStatistics.Totals()
        change(&delta)
        state.withLock { state in
            state.statistics.session = Self.sum(state.statistics.session, delta)
            state.statistics.allTime = Self.sum(state.statistics.allTime, delta)
            scheduleSave(&state)
        }
    }

    func downloaded(_ bytes: Int) { count { $0.downloadedBytes = Int64(bytes) } }
    func uploaded(_ bytes: Int) { count { $0.uploadedBytes = Int64(bytes) } }
    func added(_ torrents: Int) { count { $0.added = torrents } }
    func completed() { count { $0.completed = 1 } }

    func torrentStarted() {
        let now = time.now()
        state.withLock { state in
            if state.active == 0 { state.activeSince = now }
            state.active += 1
        }
    }

    func torrentStopped() {
        countTime()
        state.withLock { $0.active -= 1 }
    }

    private func countTime() {
        let now = time.now()
        state.withLock { state in
            guard state.active > 0 else { return }
            let seconds = max(0, (now - state.activeSince).seconds)
            state.activeSince = now
            state.statistics.session.activeSeconds += seconds
            state.statistics.allTime.activeSeconds += seconds
            if seconds > 0 { scheduleSave(&state) }
        }
    }

    /// Waits for the file to be read.
    func current() async -> TorrentStatistics {
        await afterWrites()
        countTime()
        return state.withLock { $0.statistics }
    }

    func reset() async {
        await afterWrites()
        let (now, date) = (time.now(), now())
        state.withLock { state in
            state.statistics = TorrentStatistics(since: date)
            state.activeSince = now
        }
        await save()
    }

    private func afterWrites() async { await withCheckedContinuation { continuation in writer.async { continuation.resume() } } }

    /// No timer runs while nothing is counted.
    private func scheduleSave(_ state: inout State) {
        guard state.saving == nil else { return }
        state.saving = Task { [weak self, time] in
            guard (try? await time.sleep(Self.saveInterval)) != nil else { return }
            await self?.save()
        }
    }

    func save() async {
        countTime()
        state.withLock { state in
            state.saving?.cancel()
            state.saving = nil
        }
        await withCheckedContinuation { continuation in
            writer.async { [self] in
                let stored = state.withLock { Stored(totals: $0.statistics.allTime, since: $0.statistics.since) }
                if let data = try? JSONEncoder().encode(stored) {
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try? AtomicFile.write(data, to: file, permissions: 0o600)
                }
                continuation.resume()
            }
        }
    }
}
