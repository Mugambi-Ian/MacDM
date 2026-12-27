import Foundation
import MacDMModels

// The owner's tracker list (spec/13 section 20.7).
extension QueueController {
    /// Replaces the trackers of a torrent, running or not, and returns the list as it is now. A running
    /// torrent goes on without a break.
    @discardableResult
    public func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]] {
        guard !isShutDown, var checked = jobs[id]?.torrent else { throw .notActive }
        try checked.setTrackers(tiers)
        let isTold = try await tellTrackers(id, checked.trackers)
        // Gone, or found to be private, while the client was answering.
        guard let current = jobs[id]?.torrent else { throw .notActive }
        guard !current.isPrivate else { throw .isPrivate }
        change(id) {
            $0.torrent?.trackers = checked.trackers
            $0.torrent?.hasEditedTrackers = true
            $0.torrent?.ownTrackers = checked.ownTrackers
        }
        // It may have been about to start, with the job as it was.
        if !isTold { _ = try? await tellTrackers(id, checked.trackers) }
        await settle()
        return checked.trackers
    }

    /// False when the torrent is not running: it takes its trackers from the job when it starts next.
    private func tellTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> Bool {
        guard let torrents, runs[id] != nil || seeds[id] != nil else { return false }
        do {
            try await torrents.setTrackers(id, tiers)
            return true
        } catch {
            guard error == .notActive else { throw error }
            return false
        }
    }

    /// The full addresses by tier, in the order of `TorrentProgress.trackers` while the torrent runs. They
    /// can hold passkeys: never log them, and show them only when the owner asks.
    public func trackerAddresses(_ id: Job.ID) async -> [[String]] {
        let running = await torrents?.trackerAddresses(id)
        return running ?? jobs[id]?.torrent?.trackers ?? []
    }
}
