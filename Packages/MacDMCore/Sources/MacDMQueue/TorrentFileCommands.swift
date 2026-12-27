import Foundation
import MacDMModels

/// A torrent whose files are being moved, renamed, looked for, or deleted.
struct FileWork {
    /// It was downloading and goes on afterwards.
    var keepsPlace: Bool
    var task: Task<TorrentState?, any Error>
}

// "Set Location…", "Rename…", "Locate…", "Download Again", and "Remove and Delete Data…"
// (spec/13 section 20.12). What throws, throws a `TorrentFilesError` and has changed nothing.
extension QueueController {
    /// "Set Location…": moves what the torrent has into another folder. It goes on seeding, or downloads
    /// on afterwards. The activity of the job is `.moving` meanwhile. Returns when all is done.
    public func moveTorrent(_ id: Job.ID, to directory: String) async throws {
        guard directory.hasPrefix("/"), let job = jobs[id] else { throw TorrentFilesError.notAvailable }
        guard job.torrent?.metadataComplete != false || job.status == .completed else {
            // A magnet link that knows nothing yet has nothing to move.
            guard fileWork[id] == nil else { throw TorrentFilesError.notAvailable }
            let wasRunning = job.status == .running
            if wasRunning, let run = runs[id] { stopRun(run, .pause) }
            change(id) { $0.destinationDirectory = directory }
            if wasRunning { launch(id) }
            return
        }
        try await workOnFiles(of: id) { torrents, job, progress in
            try await torrents.moveFiles(job, to: directory, name: nil, progress: progress)
        } finish: { job, state in
            if job.status != .completed { job.destinationDirectory = directory }
            self.followFiles(state.path, &job)
        }
    }

    /// Stops a move. Everything is where it was, unless it was over already.
    public func cancelTorrentMove(_ id: Job.ID) async { await cancelFileWork([id]) }

    /// "Rename…" for the whole torrent: its file or folder, and its name in the list.
    public func renameTorrent(_ id: Job.ID, to text: String) async throws {
        let name = FileName.sanitise(text)
        guard let job = jobs[id], job.torrent != nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TorrentFilesError.invalidName }
        guard job.status == .completed, let path = job.finalPath else {
            // The partial file keeps its name until the end; the finished one gets the new name.
            guard job.status != .processing else { throw TorrentFilesError.notAvailable }
            return await update(id, .name(name))
        }
        try await workOnFiles(of: id) { torrents, job, progress in
            try await torrents.moveFiles(job, to: (path as NSString).deletingLastPathComponent, name: name, progress: progress)
        } finish: { job, state in
            self.followFiles(state.path, &job)
            job.name = name
            job.explicitName = true
        }
    }

    /// Gives a file inside the torrent another name. `file` counts as in `TorrentState.files`.
    public func renameTorrentFile(_ id: Job.ID, _ file: Int, to text: String) async throws {
        let name = FileName.sanitise(text)
        guard let job = jobs[id], let torrent = job.torrent, torrent.files.indices.contains(file),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TorrentFilesError.invalidName }
        // The only file is the torrent.
        if torrent.files.count == 1, torrent.files[0].path.count == 1 {
            var isFolder: ObjCBool = false
            let isThere = (job.finalPath ?? torrent.path).map { FileManager.default.fileExists(atPath: $0, isDirectory: &isFolder) } ?? false
            if !isThere || !isFolder.boolValue { return try await renameTorrent(id, to: text) }
        }
        try await workOnFiles(of: id, stops: false) { torrents, job, _ in
            try await torrents.renameFile(job, file, to: name)
        } finish: { job, state in
            guard let files = job.torrent?.files, files.count == state.files.count else { return }
            for index in files.indices { job.torrent?.files[index].path = state.files[index].path }
        }
    }

    /// "Locate…": the owner shows where the files are now, or the folder they are in. They are checked,
    /// and then seeded or downloaded on.
    public func locateTorrent(_ id: Job.ID, at place: URL) async throws {
        try await workOnFiles(of: id) { torrents, job, _ in
            try await torrents.locateFiles(job, at: place.path(percentEncoded: false))
        } finish: { job, state in
            guard let path = state.path else { return }
            if job.status == .completed {
                job.finalPath = path
                job.torrent?.seeding = .notStarted
            } else {
                job.destinationDirectory = (path as NSString).deletingLastPathComponent
            }
        }
        seedHolds.remove(id)
        if let status = jobs[id]?.status, status == .failed { requeue(id) }
        reschedule()
        await settle()
    }

    /// "Download Again" for a torrent whose files are missing. What is still there is checked and kept.
    public func downloadTorrentAgain(_ id: Job.ID) async {
        guard let job = jobs[id], let torrent = job.torrent else { return }
        if job.status == .completed, (try? await reopen(id, torrent.files)) != nil { return }
        await restart([id])
    }

    /// "Remove and Delete Data…": what the torrent has goes to the Trash, then the job is removed. Files
    /// that others have put into its folder stay. A torrent whose data cannot be moved to the Trash stays
    /// in the list; the ids of those are returned.
    public func removeWithData(_ ids: [Job.ID]) async -> [Job.ID] {
        guard !isShutDown else { return ids }
        var failed: [Job.ID] = []
        for id in ids {
            guard let job = jobs[id], job.torrent != nil else { continue }
            guard let trash = environment.trash else {
                failed.append(id)
                continue
            }
            do {
                // Before that, nothing has been downloaded.
                if job.torrent?.metadataComplete == true || job.finalPath != nil {
                    stopSeed(id)
                    try await workOnFiles(of: id) { torrents, job, _ in
                        for file in await torrents.filesOnDisk(job) { try await trash(file) }
                        return nil
                    } finish: { _, _ in }
                }
                await remove([id], partFile: .delete)
            } catch {
                failed.append(id)
            }
        }
        return failed
    }

    /// Stops "Check Files". What was known before still counts.
    public func cancelRecheck(_ ids: [Job.ID]) async {
        for id in ids where jobs[id]?.torrent != nil {
            await torrents?.cancelRecheck(id)
        }
    }

    // MARK: Files of a completed torrent

    /// Other files are wanted. New ones are downloaded; those not wanted any more stay on disk.
    func reselect(_ files: [TorrentFile], of id: Job.ID) async {
        guard let job = jobs[id], let torrent = job.torrent, files.count == torrent.files.count, files.contains(where: \.wanted),
              job.status == .completed, fileWork[id] == nil else { return }
        guard zip(torrent.files, files).contains(where: { !$0.wanted && $1.wanted }) else {
            change(id) {
                for index in files.indices {
                    $0.torrent?.files[index].wanted = files[index].wanted
                    $0.torrent?.files[index].priority = min(max(files[index].priority, -1), 1)
                }
                $0.totalBytes = $0.torrent?.wantedBytes
            }
            relaunchTorrent(id)
            reschedule()
            return await settle()
        }
        do { try await reopen(id, files) } catch {
            addWarning((error as? TorrentFilesError ?? .notAvailable).message, to: id)
        }
    }

    /// A completed torrent becomes a download again.
    private func reopen(_ id: Job.ID, _ files: [TorrentFile]) async throws {
        stopSeed(id)
        try await workOnFiles(of: id) { torrents, job, _ in
            try await torrents.reopen(job, files: files)
        } finish: { job, state in
            guard let path = job.finalPath else { return }
            // Under the name and in the folder it has now, it will be put back.
            job.name = (path as NSString).lastPathComponent
            job.explicitName = true
            job.destinationDirectory = (path as NSString).deletingLastPathComponent
            job.torrent?.files = state.files
            job.torrent?.path = state.path
            job.torrent?.seeding = .notStarted
            job.totalBytes = job.torrent?.wantedBytes
            job.finalPath = nil
            job.completedAt = nil
            job.lastError = nil
        }
        setStatus(id, .queued)
        reschedule()
        await settle()
    }

    /// "Check Files" found wrong pieces: only those are downloaded again.
    func repair(_ id: Job.ID) {
        Task {
            guard let files = self.jobs[id]?.torrent?.files, self.jobs[id]?.status == .completed, !self.isShutDown else { return }
            do { try await self.reopen(id, files) } catch {
                if let path = self.jobs[id]?.finalPath, !FileManager.default.fileExists(atPath: path) {
                    // Nothing is there to repair. The owner may know where it went.
                    return self.change(id) { $0.torrent?.seeding = .stopped(.filesMissing) }
                }
                self.addWarning((error as? TorrentFilesError ?? .notAvailable).message, to: id)
            }
        }
    }

    // MARK: Helpers

    /// The client says where the torrent is: after a move, also one that a crash had interrupted.
    func followFiles(_ path: String?, _ job: inout Job) {
        guard let path, path.hasPrefix("/") else { return }
        let folder = (path as NSString).deletingLastPathComponent
        if job.status == .completed {
            guard job.finalPath != path else { return }
            job.finalPath = path
            job.destinationDirectory = folder
        } else if path.hasSuffix(FileName.partSuffix), URL(filePath: folder).standardizedFileURL != URL(filePath: job.destinationDirectory).standardizedFileURL {
            job.destinationDirectory = folder
        }
    }

    func cancelFileWork(_ ids: [Job.ID]) async {
        let running = ids.compactMap { fileWork[$0]?.task }
        for task in running { task.cancel() }
        for task in running { _ = await task.result }
    }

    /// Runs `work` while the torrent does not start. A running download stops first and goes on
    /// afterwards; a seeding one is only stopped when it cannot be done otherwise.
    private func workOnFiles(of id: Job.ID, stops: Bool = true,
                             _ work: @escaping @Sendable (any TorrentDownloading, Job, @escaping @Sendable (Double) -> Void) async throws -> TorrentState?,
                             finish: (inout Job, TorrentState) -> Void) async throws {
        // The owner sees already that files are missing, and the client is about to let go of the torrent.
        if case .stopped(.filesMissing)? = jobs[id]?.torrent?.seeding, let seed = seeds[id] { await seed.task?.value }
        guard let torrents, let job = jobs[id], job.torrent != nil, job.status != .processing, fileWork[id] == nil, !isShutDown,
              seeds[id]?.isCheckOnly != true else { throw TorrentFilesError.notAvailable }
        let isRunning = job.status == .running
        if isRunning, stops {
            guard let run = runs[id], run.backend == .torrent, run.finished == nil else { throw TorrentFilesError.notAvailable }
            stopRun(run, .pause)
            setStatus(id, .queued)
        }
        let previous = seeds[id] == nil && (stops || !isRunning) ? teardowns[id] : nil
        let task = Task { () throws -> TorrentState? in
            await previous?.value
            await self.waitForStart(id)
            guard let job = self.jobs[id] else { throw TorrentFilesError.notAvailable }
            try Task.checkCancellation()
            return try await work(torrents, job) { [weak self] fraction in
                Task { await self?.moving(id, fraction) }
            }
        }
        fileWork[id] = FileWork(keepsPlace: isRunning && stops, task: task)
        // Others may use the place of a seed, but not start this one.
        let result = await task.result
        fileWork[id] = nil
        if case .moving? = activities[id]?.torrent?.phase { setActivity(id, JobActivity()) }
        defer { reschedule() }
        switch result {
        case .success(let state):
            guard let state, jobs[id] != nil else { break }
            change(id) {
                finish(&$0, state)
                if let path = state.path { $0.torrent?.path = path }
            }
            for directory in Set([job.destinationDirectory, jobs[id]?.destinationDirectory ?? job.destinationDirectory]) { assignArchiveSets(in: directory) }
        case .failure(let error):
            if error is CancellationError { throw TorrentFilesError.cancelled }
            throw error
        }
        await settle()
    }

    private func moving(_ id: Job.ID, _ fraction: Double) {
        guard fileWork[id] != nil else { return }
        setActivity(id, JobActivity(torrent: TorrentActivity(phase: .moving(fraction))))
    }
}
