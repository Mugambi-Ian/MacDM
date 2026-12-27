import Foundation
import MacDMModels

// "Create Torrent…" (spec/13 section 20.13).
extension QueueController {
    /// Name, size and number of pieces, for the sheet. Reads no file. Throws a `TorrentCreationError`.
    public func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary {
        guard let torrents else { throw TorrentFilesError.notAvailable }
        return try await torrents.summarizeTorrent(recipe)
    }

    /// Hashes the files, writes the `.torrent` file to `output`, which the save panel has asked about,
    /// and seeds the torrent if wanted. Cancelling the task stops it and leaves nothing behind.
    /// Throws a `TorrentCreationError` or `CancellationError`. `job` is nil when it does not seed.
    public func createTorrent(_ recipe: TorrentRecipe, output: URL, startSeeding: Bool = true,
                              progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> (torrent: CreatedTorrent, job: Job.ID?) {
        guard let torrents, !isShutDown else { throw TorrentFilesError.notAvailable }
        let torrent = try await torrents.createTorrent(recipe, progress: progress)
        try Task.checkCancellation()
        do { try torrent.data.write(to: output, options: .atomic) } catch { throw TorrentCreationError.cannotWrite }
        guard startSeeding else { return (torrent, nil) }
        if let existing = job(sameAs: torrent.state) {
            await setSeeding([existing.id], active: true)
            return (torrent, existing.id)
        }
        let preview = try await torrents.inspect(.file(torrent.data))
        var path = recipe.source.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        var state = preview.state
        state.files = torrent.state.files
        // Entered by hand a moment ago.
        state.ownTrackers = state.trackers.flatMap { $0 }
        // They were hashed a moment ago.
        state.options.skipsCheck = true
        // Asked for, whatever happens to downloads.
        if settings.torrentSeedPolicy == .stopWhenComplete { state.seedPolicy = .forever }
        let now = environment.now().roundedToMilliseconds
        let job = Job(kind: .torrent, name: torrent.name, explicitName: true, sources: [Source(url: preview.sourceURL)],
                      destinationDirectory: (path as NSString).deletingLastPathComponent, finalPath: path, totalBytes: state.wantedBytes,
                      receivedBytes: state.wantedBytes, status: .completed, category: Self.category(torrent.name, state),
                      queueIndex: (jobs.values.map(\.queueIndex).max() ?? 0) + 1, torrent: state, completedAt: now)
        await insert([job])
        await torrents.countAdded(1)
        return (torrent, job.id)
    }
}
