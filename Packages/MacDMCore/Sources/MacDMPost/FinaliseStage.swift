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
        try prepareDirectory(&context, device: partInfo.st_dev)
        let target = context.targetDirectory.appending(path: name, directoryHint: .notDirectory)

        var action = Action.number
        if let existing = Self.info(target) {
            action = try await choose(context, existing: target)
            if action != .number, existing.st_mode & S_IFMT == S_IFDIR {
                context.warn("A folder is named “\(name)”, so the file was given a new name.")
                action = .number
            }
        }
        // The last chance to stop: what follows changes the owner's files and does not suspend.
        try Task.checkCancellation()

        switch action {
        case .skip where Self.info(target) != nil:
            try discard(part, context: context)
            context.isFinalised = true
            context.warn("A file named “\(name)” already exists in “\(context.targetDirectory.lastPathComponent)”. "
                + "It was kept and the new download was moved to the Trash.")
            complete(&context, at: nil)
        default:
            let download = downloadRecord(&context)
            // Set before the rename, so that the file never appears without its quarantine mark.
            for problem in FileMetadata.apply(to: part, source: download.url, referrer: context.job.request.referer,
                                              modified: download.lastModified) {
                context.warn(problem)
            }
            if action == .overwrite, Self.info(target) != nil { try discard(target, context: context) }
            let file = try move(part, to: name, in: context.targetDirectory)
            context.isFinalised = true
            context.job.name = file.lastPathComponent
            await context.environment.system.downloadFinished(file)
            complete(&context, at: file)
        }
    }

    /// Creates the category folder. One on another volume cannot be renamed into, so the file then
    /// stays in the destination folder.
    private func prepareDirectory(_ context: inout PostContext, device: dev_t) throws {
        let destination = URL(filePath: context.job.destinationDirectory, directoryHint: .isDirectory)
        guard context.targetDirectory != destination else { return }
        do {
            try FileManager.default.createDirectory(at: context.targetDirectory, withIntermediateDirectories: true)
        } catch {
            throw JobError(code: "sortFailed", message: "The category folder could not be created.",
                           detail: PostPipeline.describe(error))
        }
        var folder = stat()
        if stat(context.targetDirectory.path(percentEncoded: false), &folder) != 0 || folder.st_dev != device {
            context.warn("“\(context.targetDirectory.lastPathComponent)” is on another volume, so the file was not sorted.")
            context.targetDirectory = destination
        }
    }

    private func choose(_ context: PostContext, existing: URL) async throws -> Action {
        switch context.settings.duplicatePolicy {
        case .number: return .number
        // Another program chose this name, so it may not replace a file (spec/07 section 3).
        case .overwrite: return context.job.origin.isCaptured ? .number : .overwrite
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

    private func discard(_ file: URL, context: PostContext) throws {
        do {
            try context.trash(file)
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
