import Foundation
import MacDMModels
import MacDMQueue
import MacDMStore
import MacDMTorrent
import os

/// Something the owner has to know about what was found at launch.
enum LaunchNotice: Sendable, Equatable {
    case jobs(StoreNotice)
    /// The settings could not be read. They were moved here and the defaults are used.
    case settingsReset(file: URL)

    var alert: AppAlert {
        switch self {
        case .jobs(.recoveredFromBackup):
            AppAlert(title: String(localized: "The download list was damaged"),
                     detail: String(localized: "It was restored from the copy made at the last launch. Check it: the newest changes may be missing."))
        case .jobs(.startedEmpty(let file)):
            AppAlert(title: String(localized: "The download list could not be restored"),
                     detail: String(localized: "It was damaged, so the list starts empty. Add your downloads again. The damaged file was kept as “\(file.lastPathComponent)” in the MacDM data folder."))
        case .jobs(.readOnlyNewerSchema):
            AppAlert(title: String(localized: "This data is from a newer MacDM"),
                     detail: String(localized: "You can look at your downloads, but changes will not be saved. Install the newest MacDM to change them."))
        case .settingsReset(let file):
            AppAlert(title: String(localized: "The settings were damaged"),
                     detail: String(localized: "MacDM starts with the default settings. Check them before you download. The damaged file was kept as “\(file.lastPathComponent)” in the MacDM data folder."))
        }
    }
}

/// `QueueController` as the app sees it, with the parts of the life cycle that involve the stores.
actor LiveQueue: QueueFacade {
    private static let log = Logger(subsystem: "local.macdm.app", category: "launch")

    let stack: CoreStack
    private var notices: [LaunchNotice] = []

    init(stack: CoreStack) { self.stack = stack }

    private nonisolated var controller: QueueController { stack.controller }

    // MARK: Life cycle

    func start() async throws {
        do {
            stack.snapshot.value = try await stack.settings.load()
        } catch {
            guard let file = try await stack.settings.setAsideDamagedFile() else { throw error }
            notices.append(.settingsReset(file: file))
            stack.snapshot.value = try await stack.settings.load()
        }
        // It was made before the settings were read.
        await stack.torrents.settingsDidChange()
        try await controller.start()

        let notice = await stack.jobs.notice()
        if let notice { notices.append(.jobs(notice)) }
        switch notice {
        case nil, .recoveredFromBackup:
            // Sidecars of jobs that left the list long ago.
            do {
                try stack.resume.deleteOrphans(keeping: Set(await controller.allJobs().map(\.id)))
            } catch {
                Self.log.error("Old resume files were not deleted: \(error, privacy: .private)")
            }
            let torrents = await controller.allJobs().filter { $0.kind == .torrent }
            stack.torrentFiles.deleteOrphans(keeping: Set(torrents.compactMap(\.torrent?.infoHash)),
                                             fetching: torrents.contains { $0.torrent == nil })
        case .startedEmpty, .readOnlyNewerSchema:
            // The list is not the real one, so the sidecars may still be wanted.
            break
        }
    }

    func takeLaunchNotices() async -> [LaunchNotice] {
        defer { notices = [] }
        return notices
    }

    /// Stops and checkpoints every download, then writes everything that is still in memory. `save` tells
    /// whether that worked.
    func shutDown() async {
        await controller.shutDown()
        try? await save()
    }

    func save() async throws {
        var problem: (any Error)?
        do { try await stack.settings.flush() } catch {
            Self.log.error("Settings were not saved: \(error, privacy: .private)")
            problem = error
        }
        do { try await stack.jobs.flush() } catch {
            Self.log.error("The download list was not saved: \(error, privacy: .private)")
            problem = error
        }
        if let problem { throw problem }
    }

    private func refreshSettings() async {
        if let settings = try? await stack.settings.load() { stack.snapshot.value = settings }
        await controller.settingsDidChange()
    }

    func settingsDidChange() async { await refreshSettings() }

    /// An import writes its settings to the store just before it hands over its jobs.
    func insert(_ jobs: [Job]) async {
        await refreshSettings()
        await controller.insert(jobs)
    }

    // MARK: Forwarded

    nonisolated func events() async -> AsyncStream<QueueEvent> { await controller.events() }
    nonisolated func allJobs() async -> [Job] { await controller.allJobs() }
    nonisolated func add(_ drafts: [JobDraft]) async -> [Job.ID] { await controller.add(drafts) }
    nonisolated func submit(_ drafts: [JobDraft]) async -> [AddOutcome] { await controller.submit(drafts) }
    nonisolated func resume(_ ids: [Job.ID]) async { await controller.resume(ids) }
    nonisolated func pause(_ ids: [Job.ID]) async { await controller.pause(ids) }
    nonisolated func startNow(_ ids: [Job.ID]) async { await controller.startNow(ids) }
    nonisolated func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async {
        await controller.remove(ids, partFile: partFile)
    }
    nonisolated func restart(_ ids: [Job.ID]) async { await controller.restart(ids) }
    nonisolated func move(_ ids: [Job.ID], before: Job.ID?) async { await controller.move(ids, before: before) }
    nonisolated func setPriority(_ ids: [Job.ID], _ p: Int) async { await controller.setPriority(ids, p) }
    nonisolated func update(_ id: Job.ID, _ change: JobEdit) async { await controller.update(id, change) }
    nonisolated func updateLink(_ id: Job.ID, newURL: URL, secrets: JobSecrets?) async throws {
        try await controller.updateLink(id, newURL: newURL, secrets: secrets)
    }
    nonisolated func pauseAll() async { await controller.pauseAll() }
    nonisolated func resumeAll() async { await controller.resumeAll() }
    nonisolated func withdraw(_ id: Job.ID) async -> Bool { await controller.withdraw(id) }
    nonisolated func inspectTorrent(_ draft: JobDraft) async throws -> TorrentPreview { try await controller.inspectTorrent(draft) }
    nonisolated func fetchMetadata(_ preview: TorrentPreview) async throws -> TorrentPreview {
        try await controller.fetchMetadata(preview)
    }
    nonisolated func forgetPreview(_ infoHash: String) async { await controller.forgetPreview(infoHash) }
    nonisolated func setSeeding(_ ids: [Job.ID], active: Bool) async { await controller.setSeeding(ids, active: active) }
    nonisolated func recheck(_ ids: [Job.ID]) async { await controller.recheck(ids) }
    nonisolated func reannounce(_ ids: [Job.ID]) async { await controller.reannounce(ids) }
    nonisolated func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress? { await controller.torrentSnapshot(id) }
    nonisolated func setTrackers(_ id: Job.ID, _ tiers: [[String]]) async throws(TrackerListError) -> [[String]] {
        try await controller.setTrackers(id, tiers)
    }
    nonisolated func trackerAddresses(_ id: Job.ID) async -> [[String]] { await controller.trackerAddresses(id) }
    nonisolated func portForwarding() async -> PortForwardingStatus? { stack.torrents.portForwardingStatus }
    nonisolated func keepAnyway(_ id: Job.ID) async { await controller.keepAnyway(id) }
    nonisolated func extract(_ id: Job.ID, into folder: URL?) async -> AsyncStream<PostEvent> {
        guard let job = await controller.allJobs().first(where: { $0.id == id }) else { return AsyncStream { $0.finish() } }
        return stack.post.extract(job, into: folder)
    }
    nonisolated func setExtraction(_ id: Job.ID, _ result: ExtractionResult?) async {
        await controller.setExtraction(id, result)
    }
    nonisolated func extractionStarted(_ id: Job.ID) async { await controller.extractionStarted(id) }
    nonisolated func stopExtracting(_ id: Job.ID) async { await stack.post.stopExtracting(id) }
    nonisolated func rename(_ id: Job.ID, to text: String) async throws { try await controller.rename(id, to: text) }
    nonisolated func relocate(_ id: Job.ID, to folder: String) async throws { try await controller.relocate(id, to: folder) }
    nonisolated func createFolder(in parent: String, named text: String) async throws -> String { try controller.createFolder(in: parent, named: text) }
    nonisolated func renameFolder(_ path: String, to text: String) async throws -> String { try await controller.renameFolder(path, to: text) }
    nonisolated func probe(_ request: JobRequest) async throws -> ProbeResult { try await stack.engine.probe(request) }
}
