import Foundation
import MacDMModels
import MacDMPost

/// Post-processing that also takes torrents, whose files already have their final names when the
/// torrent client is done (spec/13 section 4). Everything else goes to the `PostProcessor` as it is.
///
/// A torrent of one file gets its part name back and then passes through the normal stages: sorting,
/// the owner's rule for names that are taken, extraction and actions. The stages know nothing of
/// folders, so a torrent with several files is only sorted here, and shown in Finder if "after each
/// download" asks for that; the owner's command and webhook do not run for it.
public struct TorrentPostProcessor: PostProcessing {
    private let base: PostProcessor
    private let settings: @Sendable () -> Settings
    private let system: any SystemActions

    public init(base: PostProcessor, settings: @escaping @Sendable () -> Settings, system: any SystemActions) {
        self.base = base
        self.settings = settings
        self.system = system
    }

    public func cancel(_ id: Job.ID) async { await base.cancel(id) }

    public func run(_ job: Job, partPath: String) -> AsyncStream<PostEvent> { run(job, partPath: partPath, wasInPlace: false) }

    public func run(_ job: Job, partPath: String, wasInPlace: Bool) -> AsyncStream<PostEvent> {
        guard job.kind == .torrent else { return base.run(job, partPath: partPath) }
        let file = URL(filePath: partPath, directoryHint: .notDirectory)
        var info = stat()
        guard lstat(partPath, &info) == 0 else {
            return Self.stream([.failed(EngineError.filesMissing.jobError())])
        }
        var job = job
        job.name = file.lastPathComponent
        if case .otherApp(let name, _) = job.origin {
            if wasInPlace { return finishInPlace(job, at: file) }
            // MacDM has put these together itself, so from here on they are its own to repair.
            job.origin = .otherApp(name: name, ownsFiles: true)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return finishFolder(job, at: file) }

        var attempt = 0
        while attempt < 100 {
            let part = file.deletingLastPathComponent()
                .appending(path: FileName.partFileName(for: job.name, attempt: attempt), directoryHint: .notDirectory)
                .path(percentEncoded: false)
            if renamex_np(partPath, part, UInt32(RENAME_EXCL)) == 0 { return runBase(job, partPath: part, original: partPath) }
            guard errno == EEXIST else { break }
            attempt += 1
        }
        // It stays where it is, which is a finished download all the same.
        return Self.stream([.done(Self.completed(job, at: file))])
    }

    /// An imported torrent can turn out to be complete where the other app has it. That app still knows
    /// it by its name, so nothing here moves or renames it.
    private func finishInPlace(_ job: Job, at file: URL) -> AsyncStream<PostEvent> {
        let (stream, output) = AsyncStream<PostEvent>.makeStream()
        Task {
            await system.downloadFinished(file)
            if (job.postActions?.afterEach ?? settings().afterEachDownload) != .none { await system.reveal([file]) }
            output.yield(.done(Self.completed(job, at: file)))
            output.finish()
        }
        return stream
    }

    private func runBase(_ job: Job, partPath: String, original: String) -> AsyncStream<PostEvent> {
        var job = job
        job.finalPath = nil
        job.destinationDirectory = (original as NSString).deletingLastPathComponent
        // Goes into the file's metadata and to the webhook. The real link can hold private keys.
        if let torrent = job.torrent, let link = TorrentLink.plainMagnet(torrent) { job.sources = [Source(url: link)] }
        let events = base.run(job, partPath: partPath)
        let (stream, output) = AsyncStream<PostEvent>.makeStream()
        let task = Task { [job] in
            for await event in events {
                if case .failed = event, renamex_np(partPath, original, UInt32(RENAME_EXCL)) == 0 {
                    // Complete and usable, whatever went wrong afterwards.
                    output.yield(.done(Self.completed(job, at: URL(filePath: original, directoryHint: .notDirectory))))
                    continue
                }
                output.yield(event)
            }
            output.finish()
        }
        output.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        return stream
    }

    private func finishFolder(_ job: Job, at folder: URL) -> AsyncStream<PostEvent> {
        let (stream, output) = AsyncStream<PostEvent>.makeStream()
        Task {
            let settings = settings()
            var folder = folder
            if settings.sortIntoCategoryFolders, Self.isSame(folder.deletingLastPathComponent(), settings.downloadDirectory) {
                output.yield(.stage(.sorting))
                if let sorted = Self.sort(folder, job.category) { folder = sorted } else {
                    output.yield(.warning("The folder could not be moved into its category folder."))
                }
            }
            await system.downloadFinished(folder)
            if (job.postActions?.afterEach ?? settings.afterEachDownload) != .none { await system.reveal([folder]) }
            output.yield(.done(Self.completed(job, at: folder)))
            output.finish()
        }
        return stream
    }

    /// nil when it stays where it is.
    private static func sort(_ folder: URL, _ category: Category) -> URL? {
        let target = folder.deletingLastPathComponent().appending(path: category.folderName, directoryHint: .isDirectory)
        guard (try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)) != nil else { return nil }
        for _ in 0..<100 {
            let place = target.appending(path: FileName.deduplicated(folder.lastPathComponent, in: target), directoryHint: .notDirectory)
            if renamex_np(folder.path(percentEncoded: false), place.path(percentEncoded: false), UInt32(RENAME_EXCL)) == 0 { return place }
            // Not to another volume (`EXDEV`): that would be a copy.
            guard errno == EEXIST else { return nil }
        }
        return nil
    }

    private static func isSame(_ a: URL, _ b: String) -> Bool {
        var first = stat()
        var second = stat()
        return stat(a.path(percentEncoded: false), &first) == 0 && stat(b, &second) == 0
            && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    private static func completed(_ job: Job, at file: URL) -> Job {
        var job = job
        job.name = file.lastPathComponent
        job.finalPath = file.path(percentEncoded: false)
        job.completedAt = Date.now.roundedToMilliseconds
        return job
    }

    private static func stream(_ events: [PostEvent]) -> AsyncStream<PostEvent> {
        AsyncStream { output in
            for event in events { output.yield(event) }
            output.finish()
        }
    }
}
