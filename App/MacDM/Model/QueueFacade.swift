import Foundation
import MacDMModels
import MacDMTorrent

/// The queue as the app sees it: the public interface of `QueueController`, plus `probe`, which the
/// Add sheet needs and which the adapter forwards to the engine.
protocol QueueFacade: TorrentFacade {
    /// Each call returns an independent stream that begins with every loaded job and a summary.
    func events() async -> AsyncStream<QueueEvent>
    func start() async throws
    /// What `start` found that the owner should know. Each is returned once.
    func takeLaunchNotices() async -> [LaunchNotice]
    func shutDown() async
    /// Writes what is still only in memory. After `shutDown` it can be tried again.
    func save() async throws
    func allJobs() async -> [Job]

    @discardableResult func add(_ drafts: [JobDraft]) async -> [Job.ID]
    func submit(_ drafts: [JobDraft]) async -> [AddOutcome]
    func insert(_ jobs: [Job]) async
    func resume(_ ids: [Job.ID]) async
    func pause(_ ids: [Job.ID]) async
    func startNow(_ ids: [Job.ID]) async
    func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async
    func restart(_ ids: [Job.ID]) async
    func move(_ ids: [Job.ID], before: Job.ID?) async
    func setPriority(_ ids: [Job.ID], _ p: Int) async
    func update(_ id: Job.ID, _ change: JobEdit) async
    /// `secrets`: what a browser gave with the new link.
    func updateLink(_ id: Job.ID, newURL: URL, secrets: JobSecrets?) async throws
    func pauseAll() async
    func resumeAll() async
    func settingsDidChange() async

    func probe(_ request: JobRequest) async throws -> ProbeResult
    /// A browser takes a download back: false when it stays because it has begun.
    func withdraw(_ id: Job.ID) async -> Bool

    // MARK: Torrents

    /// What the Add sheet shows. A web address is fetched; a magnet link has no files yet.
    func inspectTorrent(_ draft: JobDraft) async throws -> TorrentPreview
    /// Asks peers for the files of a magnet link. Cancelling the task stops it.
    func fetchMetadata(_ preview: TorrentPreview) async throws -> TorrentPreview
    /// The sheet was closed without adding this torrent.
    func forgetPreview(_ infoHash: String) async
    func setSeeding(_ ids: [Job.ID], active: Bool) async
    func recheck(_ ids: [Job.ID]) async
    func reannounce(_ ids: [Job.ID]) async
    func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress?
    /// Replaces the whole list, in tiers. Returns it as it is now.
    @discardableResult
    func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]]
    /// The full addresses, which can hold passkeys: never log them, and show them only when asked.
    func trackerAddresses(_ id: Job.ID) async -> [[String]]
    /// nil without a torrent client.
    func portForwarding() async -> PortForwardingStatus?

    // MARK: After the download

    /// "Keep Anyway" after a checksum mismatch.
    func keepAnyway(_ id: Job.ID) async
    /// "Extract" on a completed archive.
    /// `folder`: where the extracted folder is made, when not beside the archive.
    func extract(_ id: Job.ID, into folder: URL?) async -> AsyncStream<PostEvent>
    /// What the row says about the extraction of its archive.
    func setExtraction(_ id: Job.ID, _ result: ExtractionResult?) async
    /// "Extract" has begun: what the last attempt said goes from the row and the warnings.
    func extractionStarted(_ id: Job.ID) async
    /// "Stop", after the owner agreed that what was unpacked so far is removed.
    func stopExtracting(_ id: Job.ID) async

    // MARK: Names and folders. What throws, throws a `TorrentFilesError` and has changed nothing.

    /// The file, when there is one already, and the name in the list.
    func rename(_ id: Job.ID, to text: String) async throws
    /// Into another folder: the finished file, a torrent with all it has, or where the file goes when done.
    func relocate(_ id: Job.ID, to folder: String) async throws
    /// Returns the path of the new, empty folder.
    func createFolder(in parent: String, named text: String) async throws -> String
    /// With all that is in it. Returns the new path.
    func renameFolder(_ path: String, to text: String) async throws -> String
}

extension QueueFacade {
    func updateLink(_ id: Job.ID, newURL: URL) async throws { try await updateLink(id, newURL: newURL, secrets: nil) }
    func takeLaunchNotices() async -> [LaunchNotice] { [] }
    func save() async throws {}
    func withdraw(_ id: Job.ID) async -> Bool { false }
    func inspectTorrent(_ draft: JobDraft) async throws -> TorrentPreview { throw EngineError.invalidTorrent("sample data") }
    func fetchMetadata(_ preview: TorrentPreview) async throws -> TorrentPreview { throw EngineError.metadataTimeout }
    func forgetPreview(_ infoHash: String) async {}
    func setSeeding(_ ids: [Job.ID], active: Bool) async {}
    func recheck(_ ids: [Job.ID]) async {}
    func reannounce(_ ids: [Job.ID]) async {}
    func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress? { nil }
    func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]] { throw .notActive }
    func trackerAddresses(_ id: Job.ID) async -> [[String]] { [] }
    func portForwarding() async -> PortForwardingStatus? { nil }
    func keepAnyway(_ id: Job.ID) async {}
    func extract(_ id: Job.ID, into folder: URL?) async -> AsyncStream<PostEvent> { AsyncStream { $0.finish() } }
    func setExtraction(_ id: Job.ID, _ result: ExtractionResult?) async {}
    func extractionStarted(_ id: Job.ID) async {}
    func stopExtracting(_ id: Job.ID) async {}
    func rename(_ id: Job.ID, to text: String) async throws { throw TorrentFilesError.notAvailable }
    func relocate(_ id: Job.ID, to folder: String) async throws { throw TorrentFilesError.notAvailable }
    func createFolder(in parent: String, named text: String) async throws -> String { throw TorrentFilesError.notAvailable }
    func renameFolder(_ path: String, to text: String) async throws -> String { throw TorrentFilesError.notAvailable }
}
