import Foundation
import MacDMModels

/// A move that is going on in a session.
struct Relocation {
    let cancel: CancelFlag
    var fraction = 0.0
    var waiters: [CheckedContinuation<Void, Never>] = []
}

extension StorageError {
    /// For the owner. `place` is the folder that was written to.
    func filesError(_ place: String) -> TorrentFilesError {
        switch code {
        case ECANCELED: .cancelled
        case EEXIST: .nameTaken((path as NSString).lastPathComponent)
        case ENOENT: path.isEmpty ? .folderMissing(place) : .filesMissing
        case ENOSPC, EDQUOT: .diskFull
        case EACCES, EPERM, EROFS: .permissionDenied(place)
        case ENAMETOOLONG, EILSEQ: .invalidName
        default: .disk(errno: code)
        }
    }
}

// Moving and renaming while the torrent is active (spec/13 section 20.12).
extension TorrentSession {
    /// Moves a seeding torrent. Peers are served all the time: from the old files until the new ones
    /// are complete and recorded.
    /// `root`: nil when the name stays.
    func relocate(to directory: String, root: String?, cancel: CancelFlag,
                  progress: @escaping @Sendable (Double) -> Void) async throws(TorrentFilesError) -> TorrentState {
        let isLate = await turn()
        defer { if isLate { nextCommand() } }
        guard phase == .seeding, let content, content.isFinished, relocation == nil, !isStopping else { throw .notAvailable }
        relocation = Relocation(cancel: cancel)
        services.files.moveBegins(infoHash)
        defer {
            services.files.moveEnds(infoHash)
            for waiter in relocation?.waiters ?? [] { waiter.resume() }
            relocation = nil
        }
        let storage = content.storage
        let source = await storage.layout
        var target = source
        target.directory = directory
        if let root { target.root = root }
        guard target.rootPath != source.rootPath else { return state() }
        let mover = TorrentMover(source: source, target: target, lengths: content.metainfo.files.map(\.length), cancel: cancel,
                                 fault: services.moveFault) { [weak self] fraction in
            progress(fraction)
            self?.post { $0.relocation?.fraction = fraction }
        }
        let before = (move: pendingMove, former: formerPlace)
        pendingMove = TorrentResume.Move(from: source.rootPath, to: target.rootPath)
        do throws(StorageError) {
            try await recordNow()
            let isRenamed = try await mover.isOnOneVolume() ? try await storage.relocate(mover) : false
            if !isRenamed {
                try await mover.copy()
                repeat {
                    pendingMove?.copied = mover.copied
                    try await recordNow()
                } while try await !mover.publish()
                try await adopt(target, storage, mover)
            }
        } catch {
            // In this order, see `discard`. If nothing can be recorded, the next launch deletes the copy.
            pendingMove?.copied = nil
            let isKnown = (try? await recordNow()) != nil
            if isKnown { await mover.discard() }
            pendingMove = before.move
            if (try? await recordNow()) != nil, !isKnown { await mover.discard() }
            throw error.filesError(directory)
        }
        // From here on the new place counts, once it is recorded.
        self.content?.path = target.rootPath
        formerPlace = source.rootPath
        if !mover.isCopy { pendingMove = nil }
        do throws(StorageError) {
            try await mover.willRecord()
            try await recordNow(needsCheck: mover.hasNews)
        } catch {
            do throws(StorageError) { try await storage.undo(mover) } catch {
                // They stay where they are now, which this session knows, and the next record will say.
                return state()
            }
            self.content?.path = source.rootPath
            (pendingMove, formerPlace) = before
            await saveQuietly()
            throw error.filesError(directory)
        }
        // What cannot be deleted is only a second copy. It is tried again when MacDM is opened next.
        let isGone = await mover.deleteSource()
        if mover.isCopy {
            pendingMove = isGone ? nil : TorrentResume.Move(from: source.rootPath, to: target.rootPath, copied: mover.copied)
            await saveQuietly(needsCheck: mover.hasNews)
        }
        if mover.hasNews { post { $0.requestCheck() } }
        if !isGone { emit(.warning(.media("Some of the old files could not be deleted from \u{201C}\(source.directory)\u{201D}."))) }
        emit(.metadata(state()))
        return state()
    }

    private func adopt(_ target: FileLayout, _ storage: TorrentStorage, _ mover: TorrentMover) async throws(StorageError) {
        do throws(StorageError) { try await storage.adopt(target) } catch {
            try? await storage.undo(mover)
            throw error
        }
    }

    private func saveQuietly(needsCheck: Bool = false) async { try? await recordNow(needsCheck: needsCheck) }

    /// Unlike `save`, this fails when the record cannot be written.
    private func recordNow(needsCheck: Bool = false) async throws(StorageError) {
        guard let record = record(needsCheck: needsCheck), let content else { throw StorageError(code: ECANCELED, path: "") }
        try await content.storage.commit(record, for: infoHash, in: services.files)
    }

    /// The end of the session stops a move and waits until everything is in one place.
    func endRelocation() async {
        guard relocation != nil else { return }
        relocation?.cancel.set()
        await withCheckedContinuation { relocation?.waiters.append($0) }
    }

    /// Gives one file another name. `file` counts as in `TorrentState.files`.
    func rename(_ file: Int, to name: String) async throws(TorrentFilesError) -> TorrentState {
        let isLate = await turn()
        defer { if isLate { nextCommand() } }
        guard [.downloading, .seeding].contains(phase), relocation == nil, !isStopping, formerPaths.isEmpty, let content,
              !content.metainfo.isSingleFile, content.files.indices.contains(file)
        else { throw .notAvailable }
        let index = content.metainfo.visibleFiles[file]
        let old = content.files[file].path
        let new = Array(old.dropLast()) + [name]
        guard new != old else { return state() }
        guard await content.storage.layout.isFree(new, for: index) else { throw .nameTaken(name) }
        guard phase == .downloading || phase == .seeding, formerPaths.isEmpty, !isStopping else { throw .notAvailable }
        // Recorded first. If the app stops in between, the file is found under its old name.
        formerPaths[file] = old
        self.content?.setPath(new, ofFile: file)
        do throws(StorageError) {
            try await recordNow()
            try services.moveFault(.rename)
            try await content.storage.rename(index, to: new)
        } catch {
            formerPaths = [:]
            self.content?.setPath(old, ofFile: file)
            await saveQuietly()
            throw error.filesError(content.path)
        }
        formerPaths = [:]
        await saveQuietly()
        emit(.metadata(state()))
        return state()
    }

    /// After a piece was stored: files that it completes lose the suffix `.part`.
    func nameCompletedFiles(_ piece: Int) {
        guard services.settings().torrentPartSuffix, let content, !content.isFinished else { return }
        let geometry = content.geometry
        for span in geometry.spans(offset: geometry.offset(of: piece), length: geometry.size(of: piece)) where !content.metainfo.files[span.file].isPadding {
            guard geometry.pieces(ofFile: span.file)?.allSatisfy({ content.picker.verified[$0] }) == true else { continue }
            content.storage.post { [weak self] storage in
                do throws(StorageError) { try storage.dropSuffix(span.file) } catch { self?.post { $0.diskFailed(error) } }
            }
        }
    }
}

extension TorrentStorage {
    /// Like `checkpoint`, but a record that cannot be written is an error.
    func commit(_ resume: TorrentResume, for hash: InfoHash, in files: TorrentFiles) throws(StorageError) {
        try sync()
        do { try files.saveResume(stamped(resume), for: hash) } catch {
            throw StorageError(code: (error as? POSIXError)?.code.rawValue ?? EIO, path: files.resumeURL(hash).lastPathComponent)
        }
    }
}
