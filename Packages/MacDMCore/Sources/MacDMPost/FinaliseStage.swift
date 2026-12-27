import Foundation
import MacDMModels

/// Stage 2, spec/09 section 3: gives the part file its final name and metadata.
struct FinaliseStage: PipelineStage {
    let stage = PostStage.finalising

    func isNeeded(_ context: PostContext) -> Bool { true }

    private enum Action { case number, overwrite, skip }

    func run(_ context: inout PostContext) async throws {
        let part = URL(filePath: context.partPath, directoryHint: .notDirectory)
        // Checked before anything existing is touched: without a new file, nothing may move.
        guard let partInfo = Self.info(part), partInfo.st_mode & S_IFMT == S_IFREG else {
            throw JobError(code: "partFileMissing", message: "The downloaded data is missing.")
        }
        let name = FileName.sanitise(context.job.name)
        try prepareDirectory(&context)
        let target = context.targetDirectory.appending(path: name, directoryHint: .notDirectory)

        var action = Action.number
        if let existing = Self.info(target) {
            action = try await choose(context, existing: target)
            if action != .number, existing.st_mode & S_IFMT == S_IFDIR {
                context.warn("A folder is named “\(name)”, so the file was given a new name.")
                action = .number
            }
        }
        // The download folder was changed after the part file was made. The bytes are brought over
        // before anything of the owner's is touched.
        var ready = part
        if action != .skip, let copy = try await copyIfElsewhere(part, partInfo, context: context) { ready = copy }
        defer { if ready != part { unlink(ready.path(percentEncoded: false)) } }
        // The last chance to stop: what follows changes the owner's files.
        try Task.checkCancellation()

        switch action {
        case .skip where Self.info(target) != nil:
            try await discard(part, context: context)
            context.isFinalised = true
            context.warn("A file named “\(name)” already exists in “\(context.targetDirectory.lastPathComponent)”. "
                + "It was kept and the new download was moved to the Trash.")
            complete(&context, at: nil)
        default:
            let download = downloadRecord(&context)
            // Set before the rename, so that the file never appears without its quarantine mark.
            for problem in FileMetadata.apply(to: ready, source: download.url, referrer: context.job.request.referer,
                                              modified: download.lastModified) {
                context.warn(problem)
            }
            if action == .overwrite, Self.info(target) != nil { try await discard(target, context: context) }
            let file = try move(ready, to: name, in: context.targetDirectory)
            context.isFinalised = true
            if ready != part { unlink(part.path(percentEncoded: false)) }
            context.job.name = file.lastPathComponent
            await context.environment.system.downloadFinished(file)
            complete(&context, at: file)
        }
    }

    /// Creates the category folder, and the destination folder if it went missing meanwhile. A category
    /// folder that is really on another volume (a mount point, a link) is not used.
    private func prepareDirectory(_ context: inout PostContext) throws {
        let destination = URL(filePath: context.job.destinationDirectory, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            throw JobError(code: "destinationMissing", message: "The destination folder is not available. Choose another folder.",
                           detail: PostPipeline.describe(error))
        }
        guard context.targetDirectory != destination else { return }
        do {
            try FileManager.default.createDirectory(at: context.targetDirectory, withIntermediateDirectories: true)
        } catch {
            throw JobError(code: "sortFailed", message: "The category folder could not be created.",
                           detail: PostPipeline.describe(error))
        }
        guard let folder = Self.device(context.targetDirectory), folder == Self.device(destination) else {
            context.warn("“\(context.targetDirectory.lastPathComponent)” is on another volume, so the file was not sorted.")
            context.targetDirectory = destination
            return
        }
    }

    private static func device(_ folder: URL) -> dev_t? {
        var info = stat()
        return stat(folder.path(percentEncoded: false), &info) == 0 ? info.st_dev : nil
    }

    /// A copy of the part file in the target folder, when the part file is on another volume. The
    /// original and its sidecar stay until the copy has its final name.
    private func copyIfElsewhere(_ part: URL, _ info: stat, context: PostContext) async throws -> URL? {
        guard let device = Self.device(context.targetDirectory), device != info.st_dev else { return nil }
        // The same name on every attempt, so that a copy cut short by a crash is replaced, not left.
        let copy = context.targetDirectory
            .appending(path: ".\(context.job.id.uuidString)\(FileName.partSuffix)", directoryHint: .notDirectory)
        unlink(copy.path(percentEncoded: false))
        do throws(VolumeCopy.Failure) {
            try await VolumeCopy.run(from: part, to: copy) { context.emit(.fraction($0)) }
            return copy
        } catch {
            switch error {
            case .cancelled:
                throw CancellationError()
            case .system(ENOSPC), .system(EDQUOT):
                let values = try? context.targetDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                throw EngineError.insufficientDiskSpace(
                    needed: Int64(info.st_size), available: Int64(values?.volumeAvailableCapacity ?? 0)).jobError()
            case .system(let code):
                throw JobError(code: "copyFailed", message: "The downloaded file could not be copied to the other disk.",
                               detail: "errno \(code)")
            }
        }
    }

    private func choose(_ context: PostContext, existing: URL) async throws -> Action {
        switch context.settings.duplicatePolicy {
        case .number: return .number
        // Another program or a feed chose this name, so it may not replace a file (spec/07 section 3).
        case .overwrite:
            let origin = context.job.origin
            return origin.isCaptured || origin.isUnattended ? .number : .overwrite
        case .skip: return .skip
        case .ask:
            // The owner's own answer, so "Replace" stands for captured downloads too.
            switch await context.environment.prompt.duplicate(job: context.job, existing: existing) {
            case .replace: return .overwrite
            case .keepBoth: return .number
            case .skip: return .skip
            }
        }
    }

    private func discard(_ file: URL, context: PostContext) async throws {
        do {
            try await context.trash(file)
        } catch {
            throw JobError(code: "trashFailed", message: "“\(file.lastPathComponent)” could not be moved to the Trash.",
                           detail: PostPipeline.describe(error))
        }
    }

    /// Renames without ever replacing: a name taken in the meantime gets the next number.
    private func move(_ part: URL, to name: String, in directory: URL) throws -> URL {
        let from = part.path(percentEncoded: false)
        var code: Int32 = 0
        for _ in 0..<100 {
            let file = directory.appending(path: FileName.deduplicated(name, in: directory), directoryHint: .notDirectory)
            let to = file.path(percentEncoded: false)
            if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return file }
            code = errno
            // Some volumes cannot do an exclusive rename; the name was free a moment ago.
            if code == ENOTSUP, Self.info(file) == nil {
                if rename(from, to) == 0 { return file }
                code = errno
            }
            if code != EEXIST { break }
        }
        throw JobError(code: "renameFailed", message: "The downloaded file could not be renamed.", detail: "errno \(code)")
    }

    /// The address the bytes came from, and the server's date, as the engine last saved them.
    private func downloadRecord(_ context: inout PostContext) -> (url: URL?, lastModified: Date?) {
        var state: ResumeState?
        do {
            state = try context.environment.resumeStore.load(context.job.id)
        } catch {
            context.warn("The server's details for this file could not be read.")
        }
        let primary = context.job.primaryURL
        let source = state?.sources.first { $0.originalURL == primary }
        return (source?.finalURL ?? primary,
                (state?.lastModified ?? source?.lastModified).flatMap(FileMetadata.httpDate))
    }

    /// `file` is nil when the download was discarded in favour of an existing file.
    private func complete(_ context: inout PostContext, at file: URL?) {
        context.job.finalPath = file?.path(percentEncoded: false)
        context.job.completedAt = Date.now.roundedToMilliseconds
        context.environment.resumeStore.delete(context.job.id)
    }

    /// `lstat`, so that a dangling symbolic link counts as a file that is there.
    private static func info(_ file: URL) -> stat? {
        var info = stat()
        return lstat(file.path(percentEncoded: false), &info) == 0 ? info : nil
    }
}
