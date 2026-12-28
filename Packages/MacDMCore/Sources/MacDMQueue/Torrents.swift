import Foundation
import MacDMModels

/// A completed torrent that is uploading. It holds no slot and does not change the job's status.
final class Seed {
    let id: Job.ID
    /// "Check Files" on a torrent that is not to seed: it stops when the check is over.
    let isCheckOnly: Bool
    let previous: Task<Void, Never>?
    var task: Task<Void, Never>?
    var isStopping = false
    var ticks = 0
    let start = Latch()

    init(id: Job.ID, isCheckOnly: Bool, previous: Task<Void, Never>?) {
        self.id = id
        self.isCheckOnly = isCheckOnly
        self.previous = previous
    }
}

/// Commands wait here until the client has been asked to start the torrent: before that it takes them for
/// commands to a torrent that rests, and changes its files next to the start. Belongs to the queue.
final class Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func wait(isolation: isolated (any Actor)? = #isolation) async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

extension JobError {
    static var torrentsUnavailable: JobError {
        JobError(code: "torrentsUnavailable", message: "Torrents are not available.")
    }
}

/// `JobError` is not an `Error` that `Result` could carry on its own.
struct Refusal: Error { let error: JobError }

// Torrents: adding, their files, and seeding (spec/13 sections 2, 9 and 11).
extension QueueController {
    /// Numbers for a row are asked for with every fourth progress event, about once a second.
    private static var ticksPerSnapshot: Int { 4 }

    func tellTorrents(_ call: @escaping @Sendable (any TorrentDownloading) async -> Void) {
        guard let torrents else { return }
        let previous = torrentChain
        torrentChain = Task {
            await previous?.value
            await call(torrents)
        }
    }

    // MARK: Adding

    /// What the Add sheet shows for a draft: a magnet link, a `file:` address, or a web address of a
    /// `.torrent` file, which is fetched. Throws an `EngineError`. The metainfo is kept in the data
    /// directory: call `forgetPreview` if no job is made.
    public func inspectTorrent(_ draft: JobDraft) async throws -> TorrentPreview {
        guard let torrents else { throw EngineError.invalidTorrent("Torrents are not available.") }
        if TorrentLink.isMagnet(draft.url) || draft.url.isFileURL { return try await torrents.inspect(input(for: draft)) }
        return try await torrents.inspect(.file(try await fetchTorrent(draft)))
    }

    /// Asks peers what a magnet link is about, before there is a job. Trackers and peers are contacted.
    /// Nothing of the torrent itself is kept. Ends with `CancellationError` when cancelled, or when a
    /// job for the torrent starts.
    public func fetchMetadata(_ preview: TorrentPreview) async throws -> TorrentPreview {
        guard let torrents, let torrentFiles, !isShutDown else { throw EngineError.metadataTimeout }
        let hash = preview.state.infoHash.lowercased()
        guard previews[hash] == nil, job(sameAs: preview.state) == nil else { throw EngineError.jobAlreadyRunning }
        let folder = try torrentFiles.fetchDirectory()
        var state = preview.state
        state.seedPolicy = .stopWhenComplete
        let job = Job(kind: .torrent, name: hash, explicitName: true, sources: [Source(url: preview.sourceURL)],
                      destinationDirectory: folder.path(percentEncoded: false), torrent: state)
        let work = Task { () throws -> TorrentState in
            var failure: EngineError?
            for await event in torrents.start(job, resume: false) {
                if case .metadata(let state) = event, state.metadataComplete { return state }
                if case .failed(let error, _) = event { failure = error }
            }
            throw failure ?? CancellationError()
        }
        let ending = Task {
            let result = await work.result
            await torrents.cancel(job.id, deleteFiles: true)
            // A torrent this small was complete before it could be stopped.
            try? FileManager.default.removeItem(at: folder.appending(path: hash))
            torrentFiles.deleteResume(hash)
            return result
        }
        previews[hash] = Preview(id: job.id, ending: Task { _ = await ending.value })
        let result = await withTaskCancellationHandler { await ending.value } onCancel: {
            Task { await torrents.cancel(job.id, deleteFiles: true) }
        }
        previews[hash] = nil
        if Task.isCancelled {
            forgetPreview(hash)
            throw CancellationError()
        }
        let found = try result.get()
        guard let data = torrentFiles.metainfo(hash) else { throw EngineError.metadataTimeout }
        var full = try await torrents.inspect(.file(data))
        full.sourceURL = preview.sourceURL
        full.state.magnet = preview.state.magnet
        if !full.state.isPrivate { full.state.trackers = Self.union(preview.state.trackers, found.trackers) }
        return full
    }

    struct Preview {
        let id: Job.ID
        let ending: Task<Void, Never>
    }

    /// A job for the torrent is about to start: the client takes a torrent only once.
    func endPreview(_ hash: String) async {
        guard let preview = previews[hash.lowercased()] else { return }
        await torrents?.cancel(preview.id, deleteFiles: true)
        await preview.ending.value
    }

    /// A `.torrent` file from the web, without a job.
    private func fetchTorrent(_ draft: JobDraft) async throws -> Data {
        guard let torrentFiles, let (url, authorization) = Self.webURL(draft.url) else { throw EngineError.invalidURL }
        let id = UUID()
        let folder = try torrentFiles.fetchDirectory()
        var secrets = draft.secrets
        secrets.authorization = secrets.authorization ?? authorization
        var request = JobRequest(job: Job(id: id, name: "\(id.uuidString).torrent", explicitName: true, sources: [Source(url: url)],
                                          destinationDirectory: folder.path(percentEncoded: false), request: draft.request))
        request.inlineSecrets = secrets
        defer { resumeStore.delete(id) }
        return try await withTaskCancellationHandler {
            for await event in await engine.start(request, resume: nil) {
                switch event {
                case .probed(let probe) where probe.total ?? 0 > TorrentLink.maximumFileSize:
                    await engine.cancel(id, deletePartFile: true)
                    throw EngineError.invalidTorrent("file size")
                case .progress(let progress) where progress.received > TorrentLink.maximumFileSize:
                    await engine.cancel(id, deletePartFile: true)
                    throw EngineError.invalidTorrent("file size")
                case .finished(let finished):
                    let file = URL(filePath: finished.partPath, directoryHint: .notDirectory)
                    defer { deleteFetched(finished.partPath) }
                    return try TorrentLink.read(file)
                case .failed(let error, _):
                    await engine.cancel(id, deletePartFile: true)
                    throw error
                case .paused:
                    await engine.cancel(id, deletePartFile: true)
                    throw EngineError.stalled
                default: break
                }
            }
            throw CancellationError()
        } onCancel: { [engine] in
            Task { await engine.cancel(id, deletePartFile: true) }
        }
    }

    /// The owner closed the Add sheet.
    public func forgetPreview(_ infoHash: String) {
        guard job(withHash: infoHash) == nil else { return }
        torrentFiles?.delete(infoHash)
    }

    /// By any hash of the torrent (`TorrentState.knownHashes`).
    func job(withHash hash: String) -> Job? { orderedJobs().first { $0.torrent?.isKnown(as: hash) == true } }

    func job(sameAs torrent: TorrentState, except id: Job.ID? = nil) -> Job? {
        orderedJobs().first { $0.id != id && $0.torrent?.isSameTorrent(as: torrent) == true }
    }

    /// Magnet links and `.torrent` files on this Mac get their torrent from the client. Other drafts
    /// come back as they are.
    func resolveTorrent(_ draft: JobDraft) async -> Result<JobDraft, Refusal> {
        guard draft.torrent == nil, TorrentLink.isMagnet(draft.url) || draft.url.isFileURL else { return .success(draft) }
        guard let torrents else {
            return .failure(Refusal(error: draft.url.isFileURL ? EngineError.invalidURL.jobError() : .torrentsUnavailable))
        }
        do {
            let preview = try await torrents.inspect(input(for: draft))
            var draft = draft
            draft.url = preview.sourceURL
            draft.kind = .torrent
            draft.torrent = preview.state
            if draft.name?.isEmpty != false || !draft.explicitName { draft.name = preview.name }
            return .success(draft)
        } catch let error as EngineError {
            return .failure(Refusal(error: error.jobError()))
        } catch {
            return .failure(Refusal(error: EngineError.invalidTorrent("\(type(of: error))").jobError()))
        }
    }

    private func input(for draft: JobDraft) throws -> TorrentInput {
        let file = draft.url
        guard file.isFileURL else { return .magnet(file.absoluteString) }
        // Only a file that the owner picked: a web page must not make MacDM read this Mac's files.
        guard draft.kind == .torrent || TorrentLink.isTorrent(file), !draft.origin.isCaptured else { throw EngineError.invalidURL }
        let data = try TorrentLink.read(file)
        // It waited there only to be read.
        if let folder = try? torrentFiles?.fetchDirectory(),
           file.deletingLastPathComponent().standardizedFileURL.path() == folder.standardizedFileURL.path() {
            _ = unlink(file.path(percentEncoded: false))
        }
        return .file(data)
    }

    /// A draft whose torrent is known. The same torrent is never added twice.
    func acceptTorrent(_ draft: JobDraft) -> AddOutcome {
        guard let state = draft.torrent, torrents != nil else { return .rejected(.torrentsUnavailable) }
        if let existing = job(sameAs: state) {
            merge(state, into: existing.id)
            return .duplicate(existing: existing.id)
        }
        let destination = draft.destinationDirectory ?? settings.downloadDirectory
        guard destination.hasPrefix("/") else {
            return .rejected(JobError(code: "invalidDestination", message: "The destination folder is not valid."))
        }
        guard !state.metadataComplete || state.files.contains(where: \.wanted) else {
            return .rejected(EngineError.invalidTorrent("No file is selected.").jobError())
        }
        let name = FileName.sanitise(draft.name ?? state.infoHash)
        let job = Job(
            id: UUID(), kind: .torrent, name: name, explicitName: draft.explicitName && draft.name != nil,
            sources: [Source(url: draft.url)], destinationDirectory: destination,
            totalBytes: state.metadataComplete ? state.wantedBytes : nil,
            status: draft.startPaused ? .paused : .queued,
            category: draft.category ?? Self.category(name, state), autoCategory: draft.category == nil,
            priority: draft.priority, queueIndex: (jobs.values.map(\.queueIndex).max() ?? 0) + 1,
            connectionPolicy: settings.defaultConnectionPolicy,
            speedLimit: draft.speedLimit.flatMap { $0 > 0 ? $0 : nil },
            origin: draft.origin, postActions: draft.postActions, torrent: state)
        jobs[job.id] = job
        persist(job)
        emit(.jobChanged(job))
        summaryChanged()
        tellTorrents { await $0.countAdded(1) }
        return .added(job.id)
    }

    static func category(_ name: String, _ state: TorrentState) -> Category { state.category(named: name) }

    /// Adds the trackers of the same torrent from elsewhere, and what a magnet link did not know.
    private func merge(_ new: TorrentState, into id: Job.ID) {
        guard let old = jobs[id]?.torrent else { return }
        if new.infoHash != old.infoHash, let torrentFiles {
            // Added by another hash of the same torrent. Its file belongs under the name the job has.
            if !old.metadataComplete, let data = torrentFiles.metainfo(new.infoHash) { try? torrentFiles.save(metainfo: data, old.infoHash) }
            if !jobs.values.contains(where: { $0.torrent?.infoHash == new.infoHash }) { torrentFiles.delete(new.infoHash) }
        }
        // A private torrent may only be announced to the trackers it came with.
        let trackers = old.isPrivate || new.isPrivate ? old.trackers : Self.union(old.trackers, new.trackers)
        let learns = !old.metadataComplete && new.metadataComplete
        guard trackers != old.trackers || learns else { return }
        change(id) {
            if learns {
                let torrent = $0.torrent
                $0.torrent = new
                // The files of the job are stored under the hash it was added by.
                $0.torrent?.infoHash = old.infoHash
                $0.torrent?.magnet = torrent?.magnet
                $0.torrent?.seedPolicy = torrent?.seedPolicy
                $0.torrent?.options = old.options
                $0.torrent?.isPrivate = new.isPrivate
                $0.torrent?.hasEditedTrackers = !new.isPrivate && old.hasEditedTrackers
                $0.torrent?.ownTrackers = new.isPrivate ? [] : old.ownTrackers
                $0.totalBytes = new.wantedBytes
            }
            $0.torrent?.trackers = learns && new.isPrivate ? new.trackers : trackers
        }
        relaunchTorrent(id)
    }

    /// Tiers of `new` that hold an address not known yet, after those of `old`.
    static func union(_ old: [[String]], _ new: [[String]]) -> [[String]] {
        var seen = Set(old.joined())
        return old + new.compactMap { tier in
            let added = tier.filter { seen.insert($0).inserted }
            return added.isEmpty ? nil : added
        }
    }

    // MARK: A `.torrent` file from the web

    /// The server says that this download is a torrent file.
    func becomeTorrent(_ run: Run) {
        let id = run.id
        guard let job = jobs[id] else { return }
        _ = discard(job, deletePartFile: true)
        change(id) {
            $0.kind = .torrent
            $0.receivedBytes = 0
            $0.totalBytes = nil
        }
        setStatus(id, .queued)
        reschedule()
    }

    func refuseTorrentFile(_ run: Run) {
        stopRun(run, .cancel(deletePartFile: true))
        fail(run.id, EngineError.invalidTorrent("file size").jobError())
    }

    private func deleteFetched(_ path: String) {
        guard path.hasSuffix(FileName.partSuffix) else { return }
        _ = unlink(path)
    }

    /// The job keeps its id and becomes the torrent that the file describes.
    func openFetchedTorrent(_ run: Run, _ finished: FinishedDownload) async {
        let id = run.id
        let result: Result<TorrentPreview, any Error>
        do {
            guard let torrents else { throw EngineError.invalidTorrent("Torrents are not available.") }
            let data = try TorrentLink.read(URL(filePath: finished.partPath, directoryHint: .notDirectory))
            result = .success(try await torrents.inspect(.file(data)))
        } catch {
            result = .failure(error)
        }
        deleteFetched(finished.partPath)
        resumeStore.delete(id)
        guard runs[id] === run else { return }
        finish(run)
        switch result {
        case .failure(let error):
            fail(id, (error as? EngineError ?? .invalidTorrent("\(type(of: error))")).jobError())
        case .success(let preview):
            if let existing = job(sameAs: preview.state, except: id) {
                merge(preview.state, into: existing.id)
                if let job = jobs[id] { drop(job, deletePartFile: true) }
                break
            }
            try? secretStore.removeAll(forJob: id)
            change(id) {
                $0.torrent = preview.state
                $0.sources = [Source(url: preview.sourceURL)]
                $0.request = RequestContext()
                if !$0.explicitName { $0.name = FileName.sanitise(preview.name) }
                $0.receivedBytes = 0
                $0.totalBytes = preview.state.wantedBytes
                if $0.autoCategory { $0.category = Self.category($0.name, preview.state) }
            }
            // Straight on, now with the torrent client.
            if jobs[id]?.status == .running { launch(id) }
        }
        reschedule()
    }

    // MARK: Events of the client

    /// The session knows its trackers, files and counters; the seeding policy is the owner's.
    /// `isCurrent`: from the session that commands go to now.
    func takeTorrentState(_ new: TorrentState, for id: Job.ID, isCurrent: Bool = true) {
        guard let job = jobs[id], let old = job.torrent, old.infoHash == new.infoHash else { return }
        change(id) {
            var state = new
            state.seedPolicy = old.seedPolicy
            // The client turns super-seeding off when it is over. A report from before the owner turned it
            // on says the same, and is followed by another one.
            state.options = old.options
            if isCurrent { state.options.superSeeding = new.options.superSeeding }
            // Good for the first start only. After that there is a record.
            if new.metadataComplete { state.options.skipsCheck = false }
            state.magnet = old.magnet ?? new.magnet
            if old.hasEditedTrackers {
                // The owner's list is kept as the owner left it, whatever order the session works in.
                state.trackers = old.trackers
                state.hasEditedTrackers = true
                state.ownTrackers = old.ownTrackers
            } else if !new.isPrivate, !new.hasEditedTrackers {
                state.trackers = Self.union(old.trackers, new.trackers)
            }
            // Said while the client was still at it.
            if old.seeding == .stopped(.byOwner), job.status == .completed { state.seeding = old.seeding }
            $0.torrent = state
            followFiles(state.path, &$0)
            guard state.metadataComplete, job.status != .completed else { return }
            $0.totalBytes = state.wantedBytes
            if $0.autoCategory { $0.category = Self.category($0.name, state) }
        }
    }

    /// After each event of a running torrent: its numbers, and its name once that is known.
    func followTorrent(_ run: Run, _ event: JobEvent) async {
        let id = run.id
        switch event {
        case .metadata(let state) where state.metadataComplete:
            guard let job = jobs[id], job.primaryURL.map(TorrentLink.isMagnet) == true, !job.explicitName, job.status == .running,
                  let data = torrentFiles?.metainfo(state.infoHash), let preview = try? await torrents?.inspect(.file(data)),
                  runs[id] === run else { return }
            change(id) {
                $0.name = FileName.sanitise(preview.name)
                if $0.autoCategory { $0.category = Self.category($0.name, state) }
            }
        case .progress:
            run.ticks += 1
            guard run.ticks % Self.ticksPerSnapshot == 1, let progress = await torrents?.torrentSnapshot(id),
                  runs[id] === run, jobs[id]?.status == .running else { return }
            setActivity(id, JobActivity(torrent: TorrentActivity(progress)))
        default:
            break
        }
    }

    /// The app stopped after the files were in place and before the job was marked completed.
    func finishInterruptedTorrent(_ job: inout Job) {
        guard job.kind == .torrent, let path = job.finalPath, FileManager.default.fileExists(atPath: path) else { return }
        job.status = .completed
        job.name = (path as NSString).lastPathComponent
        job.completedAt = job.completedAt ?? Date.now.roundedToMilliseconds
    }

    // MARK: Files in the data directory

    /// Once the client is done with a job that was removed or starts over.
    func deleteTorrentFiles(of job: Job) {
        guard let hash = job.torrent?.infoHash, let torrentFiles else { return }
        if let current = self.job(withHash: hash) {
            // Restarted. After an undo its progress is still wanted.
            if current.id == job.id, current.receivedBytes == 0 { torrentFiles.deleteResume(hash) }
        } else {
            torrentFiles.delete(hash)
        }
    }

    func rememberMetainfo(of job: Job) {
        guard let hash = job.torrent?.infoHash, let data = torrentFiles?.metainfo(hash) else { return }
        removedMetainfo.removeAll { $0.hash == hash }
        removedMetainfo.append((hash, data))
        while removedMetainfo.count > 50 || removedMetainfo.reduce(0, { $0 + $1.data.count }) > 32 * 1024 * 1024 {
            removedMetainfo.removeFirst()
        }
    }

    /// Undo of Remove. A deletion that is still on its way sees the job and leaves the file alone.
    func restoreMetainfo(of job: Job) {
        guard let hash = job.torrent?.infoHash, let saved = removedMetainfo.first(where: { $0.hash == hash }) else { return }
        try? torrentFiles?.save(metainfo: saved.data, hash)
    }

    // MARK: Edits

    func selectFiles(_ files: [TorrentFile], of id: Job.ID) {
        guard let current = jobs[id]?.torrent, files.count == current.files.count, files.contains(where: \.wanted) else { return }
        var selection = current.files
        for index in selection.indices {
            selection[index].wanted = files[index].wanted
            selection[index].priority = min(max(files[index].priority, -1), 1)
        }
        guard selection != current.files else { return }
        change(id) {
            $0.torrent?.files = selection
            $0.totalBytes = $0.torrent?.wantedBytes
        }
        if runs[id]?.backend == .torrent { tellTorrents { [selection] in await $0.setFileSelection(id, selection) } }
    }

    func setSeedPolicy(_ policy: SeedPolicy?, of id: Job.ID) {
        guard let job = jobs[id], let torrent = job.torrent, torrent.seedPolicy != policy else { return }
        change(id) {
            $0.torrent?.seedPolicy = policy
            // The new goal may not be reached yet; the client finds out.
            if job.status == .completed, torrent.seeding == .stopped(.policyMet) { $0.torrent?.seeding = .notStarted }
        }
        seedHolds.remove(id)
        relaunchTorrent(id)
    }

    func setTorrentOptions(_ options: TorrentOptions, of id: Job.ID) {
        let options = options.normalised
        guard let torrent = jobs[id]?.torrent, torrent.options != options else { return }
        change(id) { $0.torrent?.options = options }
        tellTorrents { await $0.setOptions(id, options) }
    }

    /// The client takes trackers, name and policy only when a torrent starts.
    func relaunchTorrent(_ id: Job.ID) {
        if let run = runs[id], run.backend == .torrent, run.phase != .processing, run.finished == nil, jobs[id]?.status == .running {
            stopRun(run, .pause)
            launch(id)
        } else if seeds[id] != nil {
            // `reschedule` starts it again.
            stopSeed(id)
        }
    }

    // MARK: Seeding

    /// "Stop Seeding" and "Start Seeding". On a torrent that is not complete it says what happens then.
    public func setSeeding(_ ids: [Job.ID], active: Bool) async {
        guard !isShutDown else { return }
        for id in ids {
            guard let job = jobs[id], let torrent = job.torrent else { continue }
            seedHolds.remove(id)
            guard job.status == .completed else {
                change(id) { $0.torrent?.seedPolicy = active ? nil : .stopWhenComplete }
                tellTorrents { await $0.setSeeding(id, active: active) }
                continue
            }
            if active {
                guard !wantsSeeding(job) else { continue }
                change(id) {
                    $0.torrent?.seeding = .notStarted
                    // Asked for although the goal is reached, so there is no goal any more.
                    if torrent.seeding == .stopped(.policyMet) || isGoalReached(torrent) { $0.torrent?.seedPolicy = .forever }
                }
            } else {
                change(id) {
                    $0.torrent?.seeding = .stopped(.byOwner)
                    $0.torrent?.options.isForced = false
                }
                stopSeed(id)
            }
        }
        reschedule()
        await settle()
    }

    private func isGoalReached(_ torrent: TorrentState) -> Bool {
        switch torrent.seedPolicy ?? settings.torrentSeedPolicy {
        case .stopWhenComplete: true
        case .untilRatio(let ratio): Double(torrent.uploadedBytes) >= ratio * Double(torrent.wantedBytes)
        case .untilMinutes, .forever: false
        }
    }

    func wantsSeeding(_ job: Job) -> Bool {
        guard job.status == .completed, job.finalPath != nil, let torrent = job.torrent else { return false }
        if case .stopped = torrent.seeding { return false }
        return true
    }

    func stopBlockedSeeds() {
        for id in Array(seeds.keys) {
            guard let job = jobs[id], job.status == .completed, blockReason(for: job, startedByOwner: false) == nil else {
                stopSeed(id)
                continue
            }
        }
    }

    func startSeed(_ id: Job.ID, checkOnly: Bool) {
        let seed = Seed(id: id, isCheckOnly: checkOnly, previous: teardowns.removeValue(forKey: id))
        seeds[id] = seed
        let uploaded = jobs[id]?.torrent?.uploadedBytes ?? 0
        let size = jobs[id]?.torrent?.wantedBytes ?? 0
        setActivity(id, JobActivity(torrent: TorrentActivity(
            phase: checkOnly ? .checking(0) : .seeding, uploadedBytes: uploaded, ratio: size > 0 ? Double(uploaded) / Double(size) : 0)))
        summaryChanged()
        seed.task = Task { await self.follow(seed) }
    }

    private func follow(_ seed: Seed) async {
        await seed.previous?.value
        defer { seed.start.open() }
        let id = seed.id
        guard seeds[id] === seed, var job = jobs[id], let torrents else { return }
        if seed.isCheckOnly { job.torrent?.seedPolicy = .forever }
        let events = torrents.start(job, resume: true)
        seed.start.open()
        for await event in events {
            switch event {
            case .metadata(let state):
                if seed.isCheckOnly {
                    if [.stopped(.filesMissing), .stopped(.damaged)].contains(state.seeding) { change(id) { $0.torrent?.seeding = state.seeding } }
                } else {
                    takeTorrentState(state, for: id, isCurrent: seeds[id] === seed)
                }
            case .warning(let warning): addWarning(warning.message, to: id)
            case .failed(let error, _): addWarning(error.message(), to: id)
            case .progress:
                seed.ticks += 1
                guard seed.ticks % Self.ticksPerSnapshot == 1, let progress = await torrents.torrentSnapshot(id),
                      seeds[id] === seed else { continue }
                setActivity(id, JobActivity(torrent: TorrentActivity(progress)))
                summaryChanged()
                if seed.isCheckOnly, progress.phase == .seeding { stopSeed(id) }
            default: break
            }
        }
        guard seeds[id] === seed else { return }
        // It ended by itself: the goal is reached, or something is wrong.
        seeds[id] = nil
        teardowns[id] = seed.task
        if let job = jobs[id], wantsSeeding(job) { seedHolds.insert(id) }
        setActivity(id, JobActivity())
        summaryChanged()
        reschedule()
        guard let job = jobs[id], job.torrent?.seeding == .stopped(.damaged) else { return }
        // A repair renames the files, which another app may still use. The owner can ask for it. Not so
        // when MacDM put the files together itself.
        if case .otherApp(let name, false) = job.origin {
            addWarning("Some of the files are not right. They came from \(name), so MacDM has not changed them. To repair them, choose Download Again.", to: id)
        } else {
            repair(id)
        }
    }

    /// Returns at once when the torrent is not about to start.
    func waitForStart(_ id: Job.ID) async {
        if let seed = seeds[id] { await seed.start.wait() }
        if let run = runs[id], run.backend == .torrent, run.phase == .preparing { await run.start.wait() }
    }

    /// nil when the job was not seeding.
    @discardableResult
    func stopSeed(_ id: Job.ID) -> Task<Void, Never>? {
        guard let seed = seeds.removeValue(forKey: id) else { return nil }
        let task = Task {
            await self.torrents?.pause(id)
            await seed.task?.value
        }
        teardowns[id] = task
        setActivity(id, JobActivity())
        summaryChanged()
        return task
    }

    // MARK: Commands with nothing to decide

    /// "Check Files". A torrent that is not active is checked when it starts next, or now if it is complete.
    public func recheck(_ ids: [Job.ID]) async {
        guard !isShutDown, let torrents else { return }
        for id in ids {
            guard let job = jobs[id], job.torrent != nil, fileWork[id] == nil else { continue }
            await teardowns[id]?.value
            await waitForStart(id)
            await torrents.recheck(id)
            guard jobs[id]?.status == .completed, seeds[id] == nil, !isShutDown else { continue }
            startSeed(id, checkOnly: true)
        }
    }

    /// "Ask Trackers for More Peers".
    public func reannounce(_ ids: [Job.ID]) async {
        for id in ids where jobs[id]?.torrent != nil { await torrents?.reannounce(id) }
    }

    /// nil when the torrent is not active.
    public func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress? { await torrents?.torrentSnapshot(id) }

    // MARK: Speed limits

    /// The global limit is one number for both kinds of download, which each keep to their own. They
    /// share it by use: whoever needs less than half leaves the rest to the other. nil: no limit.
    func torrentShare(of global: Int64?) -> Int64? {
        guard let global else { return nil }
        var torrentRate = 0.0
        var otherRate = 0.0
        var hasTorrents = false
        var hasOthers = false
        // What is exempt from the limit takes no part of it.
        for job in jobs.values where job.status == .running && job.torrent?.options.ignoresGlobalLimits != true {
            let rate = latestProgress[job.id]?.bytesPerSecond ?? 0
            if job.kind == .torrent, job.torrent != nil {
                hasTorrents = true
                torrentRate += rate
            } else {
                hasOthers = true
                otherRate += rate
            }
        }
        return Self.torrentShare(of: global, torrents: hasTorrents ? torrentRate : nil, others: hasOthers ? otherRate : nil)
    }

    /// `nil` rates mean that nothing of that kind runs.
    static func torrentShare(of global: Int64, torrents: Double?, others: Double?) -> Int64 {
        guard let torrents else { return 0 }
        guard let others else { return max(1, global) }
        let limit = Double(global)
        // In twentieths, so that the limits do not change with every measurement. The two extra parts
        // are room to grow into.
        func parts(_ rate: Double) -> Int { min(20, Int((max(0, rate) / max(1, limit) * 20).rounded(.up)) + 2) }
        let wanted = parts(torrents)
        let other = parts(others)
        let share = if wanted + other <= 20 { wanted + (20 - wanted - other) / 2 }
            else if wanted < 10 { wanted } else if other < 10 { 20 - other } else { 10 }
        return max(1, global / 20 * Int64(share) + global % 20 * Int64(share) / 20)
    }
}
