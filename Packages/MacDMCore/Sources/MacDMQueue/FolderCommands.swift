import Foundation
import MacDMModels

// "Rename…", "Move To…", "New Folder…" and the renaming of a folder in the tree (spec/05 section 2.4).
// What throws, throws a `TorrentFilesError` and has changed nothing.
extension QueueController {
    /// Gives a download another name: its file when it has one already, and its name in the list.
    public func rename(_ id: Job.ID, to text: String) async throws {
        guard !isShutDown, let job = jobs[id] else { throw TorrentFilesError.notAvailable }
        if job.kind == .torrent { return try await renameTorrent(id, to: text) }
        guard let name = FolderPath.name(text) else { throw TorrentFilesError.invalidName }
        guard job.status != .processing, fileWork[id] == nil, !relocating.contains(id) else { throw TorrentFilesError.notAvailable }
        guard job.status == .completed else {
            // The partial file keeps its name until the end; the finished one gets the new name.
            return await update(id, .name(name))
        }
        guard let path = job.finalPath, Self.exists(path) else { throw TorrentFilesError.fileMissing(job.name) }
        let folder = (path as NSString).deletingLastPathComponent
        let target = (folder as NSString).appendingPathComponent(name)
        if target != path { try Self.rename(path, to: target) }
        change(id) {
            $0.finalPath = target
            $0.name = name
            $0.explicitName = true
            if $0.autoCategory { $0.category = .classify(fileName: name) }
        }
        assignArchiveSets(in: job.destinationDirectory)
        await settle()
    }

    /// Puts a download into another folder: the file when it is complete, a torrent with all it has so
    /// far, and otherwise where the file goes once it is complete. A running download goes on.
    public func relocate(_ id: Job.ID, to folder: String) async throws {
        guard !isShutDown, folder.hasPrefix("/"), let job = jobs[id] else { throw TorrentFilesError.notAvailable }
        let directory = FolderPath.clean(folder)
        if job.kind == .torrent { return try await moveTorrent(id, to: directory) }
        guard job.status != .processing, fileWork[id] == nil, !relocating.contains(id) else { throw TorrentFilesError.notAvailable }
        guard Self.isFolder(directory) else { throw TorrentFilesError.folderMissing(directory) }
        guard job.status == .completed else { return await redirect(job, to: directory) }

        guard let path = job.finalPath, Self.exists(path) else { throw TorrentFilesError.fileMissing(job.name) }
        let target = (directory as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        guard target != FolderPath.clean(path) else { return }
        do throws(TorrentFilesError) { try Self.rename(path, to: target) } catch {
            guard error == .disk(errno: EXDEV) else { throw error }
            try await carry(id, from: path, to: target)
        }
        change(id) {
            $0.finalPath = target
            $0.destinationDirectory = directory
        }
        assignArchiveSets(in: job.destinationDirectory)
        assignArchiveSets(in: directory)
        await settle()
    }

    /// To another disk: a copy is made, and takes its name only when it is whole.
    func carry(_ id: Job.ID, from path: String, to target: String) async throws {
        relocating.insert(id)
        let copied = await Self.copyAway(path, beside: target)
        relocating.remove(id)
        let hidden = try copied.get()
        // Meanwhile the owner may have removed the download, or begun it again.
        guard let now = jobs[id], now.status == .completed, now.finalPath == path else {
            _ = unlink(hidden)
            throw TorrentFilesError.notAvailable
        }
        do { try Self.rename(hidden, to: target) } catch {
            _ = unlink(hidden)
            throw error
        }
        if unlink(path) != 0 { addWarning("The file was copied to its new folder, but the old copy could not be deleted.", to: id) }
    }

    private nonisolated static func copyAway(_ path: String, beside target: String) async -> Result<String, TorrentFilesError> {
        do throws(TorrentFilesError) { return .success(try copy(path, beside: target)) } catch { return .failure(error) }
    }

    /// An unfinished download is bound for another folder. What has arrived stays where it is until the
    /// end (`FinaliseStage`), so nothing is copied now.
    private func redirect(_ job: Job, to directory: String) async {
        guard directory != FolderPath.clean(job.destinationDirectory) else { return }
        if job.status == .running, let run = runs[job.id] {
            // The engine holds the old folder. It lets go, and takes the download up again at once.
            guard run.phase != .processing else { return }
            stopRun(run, .pause)
            change(job.id) { $0.destinationDirectory = directory }
            forgetEmptyPart(of: job.id)
            launch(job.id)
            assignArchiveSets(in: job.destinationDirectory)
            assignArchiveSets(in: directory)
        } else {
            apply(.destinationDirectory(directory), to: job.id)
        }
        reschedule()
        await settle()
    }

    /// Makes an empty folder. Returns its path.
    public nonisolated func createFolder(in parent: String, named text: String) throws(TorrentFilesError) -> String {
        guard parent.hasPrefix("/"), let name = FolderPath.name(text) else { throw .invalidName }
        let path = (FolderPath.clean(parent) as NSString).appendingPathComponent(name)
        guard !Self.exists(path) else { throw .nameTaken(name) }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        } catch {
            throw Self.failure((error as NSError).underlyingErrors.compactMap { ($0 as NSError).domain == NSPOSIXErrorDomain ? Int32(($0 as NSError).code) : nil }.first ?? EIO, at: parent)
        }
        return path
    }

    /// Gives a folder another name, with all that is in it, also what MacDM did not download. The
    /// downloads in it follow: one that is running or seeding stops for the moment and then goes on.
    /// Returns the new path.
    public func renameFolder(_ path: String, to text: String) async throws -> String {
        guard !isShutDown, path.hasPrefix("/") else { throw TorrentFilesError.notAvailable }
        guard let name = FolderPath.name(text) else { throw TorrentFilesError.invalidName }
        let old = FolderPath.clean(path)
        let new = ((old as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
        guard new != old else { return old }
        guard !FolderPath.isKept(old, home: NSHomeDirectory(), needed: [settings.downloadDirectory, settings.torrentWatchFolder]) else {
            throw TorrentFilesError.folderKept((old as NSString).lastPathComponent)
        }
        let isThere = Self.isFolder(old)
        if isThere, Self.exists(new), !Self.isSame(old, new) { throw TorrentFilesError.nameTaken(name) }

        let inside = jobs.values.filter { job in
            if Self.places(of: job).contains(where: { FolderPath.isInside($0, old) }) { return true }
            // A partial file can be somewhere else than the download is bound for.
            guard job.kind != .torrent, job.status != .completed, let part = try? resumeStore.load(job.id) else { return false }
            return FolderPath.isInside(part.partPath, old)
        }
        guard !inside.contains(where: { $0.status == .processing || fileWork[$0.id] != nil || relocating.contains($0.id) || seeds[$0.id]?.isCheckOnly == true }) else {
            throw TorrentFilesError.notAvailable
        }

        var stopping: [Task<Void, Never>] = []
        var running: Set<Job.ID> = []
        for job in inside {
            if let run = runs[job.id] {
                stopping.append(stopRun(run, .pause))
                setStatus(job.id, .queued)
                running.insert(job.id)
            } else if let task = stopSeed(job.id) ?? teardowns[job.id] {
                stopping.append(task)
            }
        }
        let ids = inside.map(\.id)
        let torrents = torrents
        let work = Task { () throws -> TorrentState? in
            // Nothing writes below the folder any more, and what each download has is on record.
            for task in stopping { await task.value }
            if isThere { try Self.rename(old, to: new) }
            // At once, before anything else can ask where a file is.
            for id in ids { self.follow(id, from: old, to: new) }
            for id in ids {
                guard let job = self.jobs[id], job.kind == .torrent else { continue }
                await torrents?.folderRenamed(job, from: old, to: new)
            }
            return nil
        }
        // None of them starts meanwhile.
        for id in ids { fileWork[id] = FileWork(keepsPlace: running.contains(id), task: work) }
        let result = await work.result
        for id in ids { fileWork[id] = nil }
        for directory in Set(ids.compactMap { jobs[$0]?.destinationDirectory }) { assignArchiveSets(in: directory) }
        reschedule()
        await settle()
        _ = try result.get()
        return new
    }

    /// Every place a job names.
    private static func places(of job: Job) -> [String] {
        [job.destinationDirectory, job.finalPath, job.torrent?.path, job.extraction?.folder].compactMap { $0 }
    }

    private func follow(_ id: Job.ID, from old: String, to new: String) {
        func moved(_ path: String?) -> String? { path.flatMap { FolderPath.moved($0, from: old, to: new) } ?? path }
        change(id) {
            $0.destinationDirectory = moved($0.destinationDirectory) ?? $0.destinationDirectory
            $0.finalPath = moved($0.finalPath)
            let place = moved($0.torrent?.path)
            $0.torrent?.path = place
            if let folder = $0.extraction?.folder { $0.extraction?.folder = moved(folder) }
        }
        // Read now: a download that was running has only just recorded how far it came.
        guard jobs[id]?.kind != .torrent, var part = try? resumeStore.load(id),
              let path = FolderPath.moved(part.partPath, from: old, to: new) else { return }
        part.partPath = path
        if (try? resumeStore.save(part)) == nil {
            addWarning("The progress of this download could not be recorded in its renamed folder. Choose Download Again if it does not go on.", to: id)
        }
    }

    // MARK: The disk

    static func exists(_ path: String) -> Bool {
        var information = stat()
        return lstat(path, &information) == 0
    }

    static func isFolder(_ path: String) -> Bool {
        var information = stat()
        return stat(path, &information) == 0 && information.st_mode & S_IFMT == S_IFDIR
    }

    /// The same file or folder under two names, as when only the case of a letter changes.
    private static func isSame(_ a: String, _ b: String) -> Bool {
        var (first, second) = (stat(), stat())
        return lstat(a, &first) == 0 && lstat(b, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// Never replaces anything. Volumes that cannot promise that in one step are asked first.
    private static func rename(_ old: String, to new: String) throws(TorrentFilesError) {
        if renamex_np(old, new, UInt32(RENAME_EXCL)) == 0 { return }
        var code = errno
        if code == ENOTSUP || code == EINVAL {
            code = exists(new) ? EEXIST : (Darwin.rename(old, new) == 0 ? 0 : errno)
        }
        if code == EEXIST, isSame(old, new) { code = Darwin.rename(old, new) == 0 ? 0 : errno }
        guard code != 0 else { return }
        if code == EEXIST || code == ENOTEMPTY { throw .nameTaken((new as NSString).lastPathComponent) }
        if code == ENOENT, !exists(old) { throw .fileMissing((old as NSString).lastPathComponent) }
        throw failure(code, at: (new as NSString).deletingLastPathComponent)
    }

    private static func failure(_ code: Int32, at folder: String) -> TorrentFilesError {
        switch code {
        case ENOENT, ENOTDIR: .folderMissing(folder)
        case EACCES, EPERM, EROFS: .permissionDenied(folder)
        case ENOSPC, EDQUOT: .diskFull
        default: .disk(errno: code)
        }
    }

    /// Copies a file to the folder of `target` under a name that nothing else uses, and returns that
    /// name. Nothing is left there when it fails.
    private static func copy(_ path: String, beside target: String) throws(TorrentFilesError) -> String {
        let folder = (target as NSString).deletingLastPathComponent
        guard !exists(target) else { throw .nameTaken((target as NSString).lastPathComponent) }
        let hidden = (folder as NSString).appendingPathComponent(".\(UUID().uuidString).macdm-moving")
        guard copyfile(path, hidden, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0 else {
            let code = errno
            _ = unlink(hidden)
            throw failure(code, at: folder)
        }
        return hidden
    }
}
