import Foundation
import MacDMModels
import MacDMQueue
import MacDMTorrent

/// The part of `QueueFacade` for the files, limits and settings of torrents. What throws has changed
/// nothing; see `QueueController` for what each does. Everything has a default, for sample data.
protocol TorrentFacade: Sendable {
    func forceStart(_ ids: [Job.ID], _ isForced: Bool) async
    /// Throws a `TorrentFilesError`, as the four after it do.
    func moveTorrent(_ id: Job.ID, to directory: String) async throws
    func renameTorrent(_ id: Job.ID, to text: String) async throws
    /// `file` counts as in `TorrentState.files`.
    func renameTorrentFile(_ id: Job.ID, _ file: Int, to text: String) async throws
    func locateTorrent(_ id: Job.ID, at place: URL) async throws
    func cancelTorrentMove(_ id: Job.ID) async
    func downloadTorrentAgain(_ id: Job.ID) async
    func cancelRecheck(_ ids: [Job.ID]) async
    /// Returns those whose files could not be moved to the Trash. They stay in the list.
    func removeWithData(_ ids: [Job.ID]) async -> [Job.ID]

    /// Throw a `TorrentCreationError`.
    func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary
    /// Cancelling the task stops it. Returns the job, if the torrent is seeded.
    func createTorrent(_ recipe: TorrentRecipe, output: URL, startSeeding: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> Job.ID?

    func watchFolderProblems() async -> AsyncStream<WatchFolderProblem>
    func blocklistStatus() async -> BlocklistStatus
    func importBlocklist(_ file: URL) async throws(BlocklistError)
    func refreshBlocklist() async throws(BlocklistError)
    func removeBlocklist() async
    func bannedPeers() async -> [BannedPeer]
    func unban(_ address: String) async
    /// Returns before it is known whether anybody answers there.
    func addPeer(_ id: Job.ID, _ address: String, port: Int) async throws(PeerCommandError)
    /// In all torrents, until `unban`; the owner's bans survive a restart.
    func banPeer(_ address: String, port: Int) async throws(PeerCommandError)
    /// nil without a torrent client.
    func torrentStatistics() async -> TorrentStatistics?
    func resetTorrentStatistics() async
}

extension TorrentFacade {
    func forceStart(_ ids: [Job.ID], _ isForced: Bool) async {}
    func moveTorrent(_ id: Job.ID, to directory: String) async throws { throw TorrentFilesError.notAvailable }
    func renameTorrent(_ id: Job.ID, to text: String) async throws { throw TorrentFilesError.notAvailable }
    func renameTorrentFile(_ id: Job.ID, _ file: Int, to text: String) async throws { throw TorrentFilesError.notAvailable }
    func locateTorrent(_ id: Job.ID, at place: URL) async throws { throw TorrentFilesError.notAvailable }
    func cancelTorrentMove(_ id: Job.ID) async {}
    func downloadTorrentAgain(_ id: Job.ID) async {}
    func cancelRecheck(_ ids: [Job.ID]) async {}
    func removeWithData(_ ids: [Job.ID]) async -> [Job.ID] { ids }
    func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary { throw TorrentFilesError.notAvailable }
    func createTorrent(_ recipe: TorrentRecipe, output: URL, startSeeding: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> Job.ID? {
        throw TorrentFilesError.notAvailable
    }
    func watchFolderProblems() async -> AsyncStream<WatchFolderProblem> { AsyncStream { $0.finish() } }
    func blocklistStatus() async -> BlocklistStatus { BlocklistStatus() }
    func importBlocklist(_ file: URL) async throws(BlocklistError) { throw .cannotRead }
    func refreshBlocklist() async throws(BlocklistError) { throw .notReachable }
    func removeBlocklist() async {}
    func bannedPeers() async -> [BannedPeer] { [] }
    func unban(_ address: String) async {}
    func addPeer(_ id: Job.ID, _ address: String, port: Int) async throws(PeerCommandError) { throw .notActive }
    func banPeer(_ address: String, port: Int) async throws(PeerCommandError) { throw .invalidAddress }
    func torrentStatistics() async -> TorrentStatistics? { nil }
    func resetTorrentStatistics() async {}
}

extension LiveQueue {
    nonisolated func forceStart(_ ids: [Job.ID], _ isForced: Bool) async { await stack.controller.forceStart(ids, isForced) }
    nonisolated func moveTorrent(_ id: Job.ID, to directory: String) async throws { try await stack.controller.moveTorrent(id, to: directory) }
    nonisolated func renameTorrent(_ id: Job.ID, to text: String) async throws { try await stack.controller.renameTorrent(id, to: text) }
    nonisolated func renameTorrentFile(_ id: Job.ID, _ file: Int, to text: String) async throws {
        try await stack.controller.renameTorrentFile(id, file, to: text)
    }
    nonisolated func locateTorrent(_ id: Job.ID, at place: URL) async throws { try await stack.controller.locateTorrent(id, at: place) }
    nonisolated func cancelTorrentMove(_ id: Job.ID) async { await stack.controller.cancelTorrentMove(id) }
    nonisolated func downloadTorrentAgain(_ id: Job.ID) async { await stack.controller.downloadTorrentAgain(id) }
    nonisolated func cancelRecheck(_ ids: [Job.ID]) async { await stack.controller.cancelRecheck(ids) }
    nonisolated func removeWithData(_ ids: [Job.ID]) async -> [Job.ID] { await stack.controller.removeWithData(ids) }
    nonisolated func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary {
        try await stack.controller.summarizeTorrent(recipe)
    }
    nonisolated func createTorrent(_ recipe: TorrentRecipe, output: URL, startSeeding: Bool,
                                   progress: @escaping @Sendable (Double) -> Void) async throws -> Job.ID? {
        try await stack.controller.createTorrent(recipe, output: output, startSeeding: startSeeding, progress: progress).job
    }
    nonisolated func watchFolderProblems() async -> AsyncStream<WatchFolderProblem> { await stack.controller.watchFolderProblems() }
    nonisolated func blocklistStatus() async -> BlocklistStatus { await stack.torrents.blocklistStatus() }
    nonisolated func importBlocklist(_ file: URL) async throws(BlocklistError) { try await stack.torrents.importBlocklist(file) }
    nonisolated func refreshBlocklist() async throws(BlocklistError) { try await stack.torrents.refreshBlocklist() }
    nonisolated func removeBlocklist() async { await stack.torrents.removeBlocklist() }
    nonisolated func bannedPeers() async -> [BannedPeer] { await stack.torrents.bannedPeers() }
    nonisolated func unban(_ address: String) async { await stack.torrents.unban(address) }
    nonisolated func addPeer(_ id: Job.ID, _ address: String, port: Int) async throws(PeerCommandError) {
        try await stack.torrents.addPeer(id, address, port: port)
    }
    nonisolated func banPeer(_ address: String, port: Int) async throws(PeerCommandError) {
        try await stack.torrents.banPeer(address, port: port)
    }
    nonisolated func torrentStatistics() async -> TorrentStatistics? { await stack.torrents.torrentStatistics() }
    nonisolated func resetTorrentStatistics() async { await stack.torrents.resetTorrentStatistics() }
}
