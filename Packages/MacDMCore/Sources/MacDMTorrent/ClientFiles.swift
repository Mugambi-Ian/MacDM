import Foundation
import MacDMModels

// The files of torrents, active or not (spec/13 section 20.12).
extension TorrentClient {
    /// A torrent that is not active, as its record and the job describe it.
    private struct Resting: Sendable {
        var hash: InfoHash
        var metainfo: Metainfo
        var resume: TorrentResume?
        var files: [TorrentFile]
        /// Of the partial or final file or folder. nil: nothing has been downloaded.
        var path: String?
        var state: TorrentState

        func layout(_ path: String) -> FileLayout {
            var layout = FileLayout(path: path, metainfo: metainfo, files: files)
            for (index, file) in zip(metainfo.visibleFiles, resume?.files ?? []) where !layout.isSingleFile {
                if let former = file.formerPath, TorrentContent.isSafe(former) { layout.former[index] = former }
            }
            return layout
        }
    }

    /// Disk work that waits for no session.
    private static func offQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in HashQueue.shared.async { continuation.resume(returning: work()) } }
    }

    /// nil also when the session was at its end, which is waited for.
    private func active(_ id: Job.ID) async -> TorrentSession? {
        guard let session = session(id), await session.hasStopped else { return session(id) }
        await session.ended()
        return nil
    }

    private func resting(_ job: Job) async throws(TorrentFilesError) -> Resting {
        guard await active(job.id) == nil, let state = job.torrent, let hash = InfoHash(state) else { throw .notAvailable }
        await ending(job.id)?.ended()
        let (files, fault) = (files, environment.moveFault)
        let found: Resting? = await Self.offQueue {
            guard let data = files.loadMetainfo(hash), let metainfo = try? Metainfo(torrentFile: data, isStored: true), metainfo.infoHash.covers(hash) else { return nil }
            let resume = files.settledResume(hash, metainfo, fault)
            let saved = state.files.isEmpty ? nil : state.files
            let selection = TorrentContent.selection(metainfo, saved: saved.map { resume?.merged($0) ?? $0 })
            var path = job.status == .completed ? job.finalPath : resume.flatMap { $0.isComplete ? nil : $0.path }
            if job.status == .completed, let final = path { path = resume?.place(insteadOf: final) ?? final }
            if let known = path, !known.hasPrefix("/") || known == "/" { path = nil }
            return Resting(hash: hash, metainfo: metainfo, resume: resume, files: selection, path: path, state: state)
        }
        guard let found else { throw .notAvailable }
        return found
    }

    private static func exists(_ path: String) -> Bool {
        var information = stat()
        return lstat(path, &information) == 0
    }

    private func state(_ resting: Resting, path: String?) -> TorrentState {
        var state = resting.state
        state.files = resting.files
        state.path = path
        return state
    }

    /// A completed torrent that MacDM has no record of gets one, so that a move can be recorded. Nothing
    /// is claimed about its pieces.
    private func record(_ resting: Resting, _ job: Job, path: String) -> TorrentResume {
        var record = resting.resume ?? TorrentResume(infoHash: resting.hash.hex, jobID: job.id, pieces: Bitfield(count: resting.metainfo.pieceCount).data,
                                                     needsCheck: true, path: path, isComplete: job.status == .completed, files: [])
        record.path = path
        record.isComplete = job.status == .completed
        let stamps = record.files.count == resting.files.count ? record.files.map(\.stamp) : resting.files.map { _ in nil }
        record.files = zip(resting.files, stamps).map { TorrentResume.File(wanted: $0.wanted, priority: $0.priority, path: $0.path, stamp: $1) }
        return record
    }

    private func save(_ record: TorrentResume, _ hash: InfoHash) async throws(TorrentFilesError) {
        let files = files
        let isSaved = await Self.offQueue { (try? files.saveResume(record, for: hash)) != nil }
        if !isSaved { throw .disk(errno: EIO) }
    }

    // MARK: Moving

    public func settleMoves(_ jobs: [Job]) async -> [Job.ID: String] {
        let (files, fault) = (files, environment.moveFault)
        let work = jobs.compactMap { job in job.torrent.flatMap { InfoHash($0) }.map { (job, $0) } }.filter { session($0.0.id) == nil }
        return await Self.offQueue {
            var places: [Job.ID: String] = [:]
            for (job, hash) in work {
                guard var resume = files.loadResume(hash), resume.jobID == job.id else { continue }
                let isInterrupted = resume.move != nil
                if isInterrupted, let data = files.loadMetainfo(hash), let metainfo = try? Metainfo(torrentFile: data, isStored: true) {
                    resume = files.settledResume(hash, metainfo, fault) ?? resume
                }
                if job.status == .completed, let final = job.finalPath {
                    let place = resume.place(insteadOf: final)
                    if place != final { places[job.id] = place }
                } else if isInterrupted, !resume.isComplete, Self.exists(resume.path) {
                    places[job.id] = resume.path
                }
            }
            return places
        }
    }

    public func moveFiles(_ job: Job, to directory: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> TorrentState {
        guard directory.hasPrefix("/") else { throw TorrentFilesError.folderMissing(directory) }
        var directory = URL(filePath: directory, directoryHint: .notDirectory).standardizedFileURL.path(percentEncoded: false)
        if directory.count > 1, directory.hasSuffix("/") { directory.removeLast() }
        if let name { try Self.validate(name) }
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            if let session = await active(job.id) {
                guard job.status == .completed else { throw TorrentFilesError.notAvailable }
                return try await session.relocate(to: directory, root: name, cancel: flag, progress: progress)
            }
            return try await moveResting(job, directory, name, flag, progress)
        } onCancel: { flag.set() }
    }

    private func moveResting(_ job: Job, _ directory: String, _ name: String?, _ cancel: CancelFlag,
                             _ progress: @escaping @Sendable (Double) -> Void) async throws(TorrentFilesError) -> TorrentState {
        let resting = try await resting(job)
        // Nothing has been downloaded: the job only has another destination.
        guard let path = resting.path, job.status == .completed || Self.exists(path) else {
            guard job.status != .completed else { throw .filesMissing }
            if resting.resume?.pieces.contains(where: { $0 != 0 }) == true { throw .filesMissing }
            return state(resting, path: nil)
        }
        let source = resting.layout(path).asFound
        // A partial download keeps the name of its part file; its own name is that of the job.
        let root = job.status == .completed ? name ?? source.root : source.root
        var target = source
        target.directory = directory
        target.root = root
        guard target.rootPath != source.rootPath else { return state(resting, path: path) }
        try await checkPresence(resting, source, isComplete: job.status == .completed)

        let mover = TorrentMover(source: source, target: target, lengths: resting.metainfo.files.map(\.length), cancel: cancel,
                                 fault: environment.moveFault, progress: progress)
        let before = record(resting, job, path: path)
        var after = before
        after.path = target.rootPath
        after.move = nil
        after.formerPlace = source.rootPath
        files.moveBegins(resting.hash)
        defer { files.moveEnds(resting.hash) }
        guard try await carry(mover, before, after, resting.hash, directory) else { return state(resting, path: target.rootPath) }
        guard mover.isCopy else { return state(resting, path: target.rootPath) }
        // What cannot be deleted now is tried again when MacDM is opened next.
        let isGone = await mover.deleteSource()
        after.needsCheck = after.needsCheck || mover.hasNews
        after.move = isGone ? nil : TorrentResume.Move(from: source.rootPath, to: target.rootPath, copied: mover.copied)
        try? await save(after, resting.hash)
        return state(resting, path: target.rootPath)
    }

    /// Puts the files in their new place and records it. When that fails everything is as before, or, if
    /// not even that is possible, the files are at the new place, and the answer is false.
    private func carry(_ mover: TorrentMover, _ before: TorrentResume, _ after: TorrentResume, _ hash: InfoHash,
                       _ directory: String) async throws(TorrentFilesError) -> Bool {
        var announced = before, after = after
        announced.move = TorrentResume.Move(from: mover.source.rootPath, to: mover.target.rootPath)
        try await save(announced, hash)
        do {
            do throws(StorageError) {
                if try await !mover.rename() {
                    try await mover.copy()
                    repeat {
                        announced.move?.copied = mover.copied
                        do { try await save(announced, hash) } catch { throw StorageError(code: EIO, path: "") }
                    } while try await !mover.publish()
                    after.move = announced.move
                    after.needsCheck = after.needsCheck || mover.hasNews
                }
            } catch { throw error.filesError(directory) }
        } catch {
            // In this order, see `discard`. If nothing can be recorded, the next launch deletes the copy.
            announced.move?.copied = nil
            let isKnown = (try? await save(announced, hash)) != nil
            if isKnown { await mover.discard() }
            if (try? await save(before, hash)) != nil, !isKnown { await mover.discard() }
            throw error as? TorrentFilesError ?? .disk(errno: EIO)
        }
        do {
            do throws(StorageError) { try await mover.willRecord() } catch { throw error.filesError(directory) }
            try await save(after, hash)
        } catch {
            guard await mover.undo() else { return false }
            try? await save(before, hash)
            throw error as? TorrentFilesError ?? .disk(errno: EIO)
        }
        return true
    }

    /// A move must not turn "missing" into "moved".
    private func checkPresence(_ resting: Resting, _ layout: FileLayout, isComplete: Bool) async throws(TorrentFilesError) {
        guard isComplete else { return }
        let storage = TorrentStorage(geometry: PieceGeometry(resting.metainfo), layout: layout, isWritable: false)
        let wanted = TorrentContent.wanted(resting.metainfo, resting.files)
        guard let present = try? await storage.survey(), !zip(wanted, present).contains(where: { $0 && !$1 }) else { throw .filesMissing }
    }

    private static func validate(_ name: String) throws(TorrentFilesError) {
        guard TorrentContent.isSafe([name]), FileName.sanitise(name) == name else { throw .invalidName }
    }

    // MARK: Renaming a file

    public func renameFile(_ job: Job, _ file: Int, to name: String) async throws -> TorrentState {
        try Self.validate(name)
        if let session = await active(job.id) { return try await session.rename(file, to: name) }
        var resting = try await resting(job)
        guard !resting.metainfo.isSingleFile, resting.files.indices.contains(file) else { throw TorrentFilesError.notAvailable }
        let old = resting.files[file].path
        let new = Array(old.dropLast()) + [name]
        guard new != old else { return state(resting, path: resting.path) }
        let index = resting.metainfo.visibleFiles[file]
        let layout = resting.path.map(resting.layout)
        guard (layout ?? resting.layout("/nowhere/none")).isFree(new, for: index) else { throw TorrentFilesError.nameTaken(name) }
        let before = resting.path.map { record(resting, job, path: $0) }
        resting.files[file].path = new
        guard let before, let layout, let path = resting.path, Self.exists(path) else {
            // There is no file yet. The job keeps the name.
            if var before {
                before.files[file].path = new
                try await save(before, resting.hash)
            }
            return state(resting, path: resting.path)
        }
        var during = before
        during.files[file].path = new
        during.files[file].formerPath = old
        try await save(during, resting.hash)
        let storage = TorrentStorage(geometry: PieceGeometry(resting.metainfo), layout: layout, isWritable: false)
        do throws(StorageError) {
            try environment.moveFault(.rename)
            try await storage.openForRenaming()
            for place in layout.places(index) where try await storage.hasFile(place) {
                try await storage.rename(index, from: place, to: new)
                break
            }
        } catch {
            try? await save(before, resting.hash)
            throw error.filesError(path)
        }
        during.files[file].formerPath = nil
        try? await save(during, resting.hash)
        return state(resting, path: path)
    }

    // MARK: Files that are elsewhere, or not wanted any more

    public func locateFiles(_ job: Job, at path: String) async throws -> TorrentState {
        guard path.hasPrefix("/") else { throw TorrentFilesError.notAvailable }
        let resting = try await resting(job)
        guard let known = resting.path else { throw TorrentFilesError.notAvailable }
        let isComplete = job.status == .completed
        let name = (known as NSString).lastPathComponent
        let wanted = TorrentContent.wanted(resting.metainfo, resting.files)
        for candidate in [path, (path as NSString).appendingPathComponent(name)] where Self.exists(candidate) {
            // Only that name is known to be a partial download of MacDM's.
            guard isComplete || (candidate as NSString).lastPathComponent == name else { continue }
            let storage = TorrentStorage(geometry: PieceGeometry(resting.metainfo), layout: resting.layout(candidate), isWritable: false)
            guard let present = try? await storage.survey() else { continue }
            let isThere = isComplete ? !zip(wanted, present).contains { $0 && !$1 } : zip(wanted, present).contains { $0 && $1 }
            guard isThere else { continue }
            var record = record(resting, job, path: resting.layout(candidate).rootPath)
            // The sizes are right. Whether the bytes are is found out before anybody gets them.
            record.needsCheck = true
            record.move = nil
            record.formerPlace = nil
            try await save(record, resting.hash)
            return state(resting, path: record.path)
        }
        throw TorrentFilesError.filesMissing
    }

    public func folderRenamed(_ job: Job, from old: String, to new: String) async {
        guard await active(job.id) == nil, let hash = job.torrent.flatMap({ InfoHash($0) }) else { return }
        await ending(job.id)?.ended()
        let files = files
        await Self.offQueue {
            guard var record = files.loadResume(hash), record.jobID == job.id, let path = FolderPath.moved(record.path, from: old, to: new) else { return }
            record.formerPlace = record.path
            record.path = path
            if let move = record.move {
                record.move = TorrentResume.Move(from: FolderPath.moved(move.from, from: old, to: new) ?? move.from,
                                                 to: FolderPath.moved(move.to, from: old, to: new) ?? move.to, copied: move.copied)
            }
            try? files.saveResume(record, for: hash)
        }
    }

    public func reopen(_ job: Job, files selection: [TorrentFile]) async throws -> TorrentState {
        var resting = try await resting(job)
        guard job.status == .completed, let path = resting.path, Self.exists(path), selection.count == resting.files.count,
              selection.contains(where: \.wanted)
        else { throw TorrentFilesError.notAvailable }
        let source = resting.layout(path)
        // Missing files are found by a check, and downloaded again.
        let isWhole = (try? await checkPresence(resting, source, isComplete: true)) != nil
        let before = record(resting, job, path: path)
        for index in resting.files.indices {
            resting.files[index].wanted = selection[index].wanted
            resting.files[index].priority = min(max(selection[index].priority, -1), 1)
        }
        var target = source
        var attempt = 0
        repeat {
            target.root = FileName.partFileName(for: source.root, attempt: attempt)
            attempt += 1
        } while Self.exists(target.rootPath) && attempt < 1_000
        var after = record(resting, job, path: target.rootPath)
        after.isComplete = false
        after.move = nil
        after.formerPlace = nil
        after.needsCheck = after.needsCheck || !isWhole
        // The record is right about either name.
        let mover = TorrentMover(source: source, target: target, lengths: resting.metainfo.files.map(\.length), fault: environment.moveFault)
        files.moveBegins(resting.hash)
        defer { files.moveEnds(resting.hash) }
        // In the same folder, so nothing is copied.
        _ = try await carry(mover, before, after, resting.hash, source.directory)
        return state(resting, path: target.rootPath)
    }

    public func filesOnDisk(_ job: Job) async -> [URL] {
        guard let resting = try? await resting(job), let path = resting.path, Self.exists(path) else { return [] }
        let root = URL(filePath: path, directoryHint: .notDirectory)
        guard !resting.metainfo.isSingleFile else { return [root] }
        let layout = resting.layout(path)
        return await Self.offQueue {
            var own: Set<String> = []
            for index in layout.locations.indices {
                for place in layout.places(index) { own.insert(FileLayout.key(Array(place.dropFirst()))) }
            }
            var isOnlyOurs = true
            var found: [URL] = []
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.producesRelativePathURLs]) else { return [] }
            for case let url as URL in walk {
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true, values?.isSymbolicLink != true { continue }
                let path = url.relativePath.split(separator: "/").map(String.init)
                if own.contains(FileLayout.key(path)) { found.append(url.absoluteURL) } else if path.last != ".DS_Store" { isOnlyOurs = false }
            }
            return isOnlyOurs ? [root] : found
        }
    }

    // MARK: Making torrents

    public func createTorrent(_ recipe: TorrentRecipe, progress: @escaping @Sendable (Double) -> Void) async throws -> CreatedTorrent {
        try await TorrentCreator.create(recipe, progress: progress)
    }

    public func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary { try await TorrentCreator.summary(recipe) }
}
