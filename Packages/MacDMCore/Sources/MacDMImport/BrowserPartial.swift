import Foundation
import MacDMModels

/// A `.crdownload` file whose bytes can be continued. The browser writes such a file from the start
/// to its end, so its length says how much there is. A browser that fetches a file in several places
/// at once leaves gaps, and its file is then longer than what it received.
struct BrowserPartial {
    static let suffix = ".crdownload"

    struct Candidate {
        var path: String
        var identity: ReadOnlyFile.Identity
        var received: Int64
        var total: Int64
        var etag: String?
        var lastModified: String?
    }

    /// nil when there is no partial file at all.
    static func find(_ row: HistoryRow, size: Int64?, forbidden: ForbiddenPlaces, now: Date) -> Result<Candidate, AdoptionRefusal>? {
        guard let path = row.currentPath, path.isAbsolutePath, path.hasSuffix(suffix), let file = try? ReadOnlyFile(path: path) else { return nil }
        do throws(AdoptionRefusal) {
            guard let identity = try? file.identity() else { throw .unreadable }
            guard let total = size else { throw .unknownSize }
            guard identity.size == row.received, row.received < total else { throw .sizeMismatch }
            // A date in the future counts as too recent.
            guard now.timeIntervalSince(identity.modified) > PartialFinder.quietSeconds else { throw .stillChanging }
            guard row.received > PartialFinder.minimumProgress else { throw .tooLittle }
            let etag = row.etag.flatMap { SavedValidator.isEntityTag($0) ? $0 : nil }
            let lastModified = row.lastModified.flatMap { SavedValidator.isHTTPDate($0) ? $0 : nil }
            guard SavedValidator.canConfirm(etag: etag, lastModified: lastModified) else { throw .noBrowserValidator }
            return .success(Candidate(path: path, identity: identity, received: row.received, total: total, etag: etag, lastModified: lastModified))
        } catch {
            return .failure(error)
        }
    }

    var hooks: ImportHooks
    var resumeStore: any ResumeStoring

    /// Copies the partial file and saves how far it goes. Returns the job as it then is, and the new
    /// file, which this made.
    func adopt(_ job: Job, _ candidate: Candidate, browser: ChromiumBrowser,
               progress: @Sendable (Double) -> Void) async throws(AdoptionRefusal) -> (job: Job, partPath: String) {
        guard let source = job.sources.first?.url, let file = try? ReadOnlyFile(path: candidate.path) else { throw .unreadable }
        guard (try? file.identity()) == candidate.identity else { throw .stillChanging }
        let target = try await PartCopier(hooks: hooks).copy(
            file, size: candidate.received, for: job, needsFullCopy: !hooks.supportsCloning(job.destinationDirectory),
            allowFullCopy: true, progress: progress)
        do throws(AdoptionRefusal) {
            let cursor = try prepare(target, candidate)
            guard (try? file.identity()) == candidate.identity else { throw .stillChanging }
            guard cursor > 0 else { throw .tooLittle }
            let now = hooks.now().roundedToMilliseconds
            let state = ResumeState(
                jobID: job.id, partPath: target, total: candidate.total, etag: candidate.etag, lastModified: candidate.lastModified,
                segments: [Segment(start: 0, end: candidate.total, cursor: cursor)],
                sources: [SourceResume(originalURL: source, etag: candidate.etag, lastModified: candidate.lastModified)],
                adoptedFrom: .browser(name: browser.name, adoptedBytes: cursor, date: now), updatedAt: now)
            do { try resumeStore.save(state) } catch {
                resumeStore.delete(job.id)
                throw .notSaved
            }
            var job = job
            job.origin = .browserHistory(name: browser.name, adopted: true)
            job.receivedBytes = cursor
            return (job, target)
        } catch {
            unlink(target)
            throw error
        }
    }

    /// Finds how far the new file can be trusted, and gives it the size the engine expects.
    private func prepare(_ target: String, _ candidate: Candidate) throws(AdoptionRefusal) -> Int64 {
        // A clone takes over the original's permissions, which may not allow writing.
        guard fchmodat(AT_FDCWD, target, 0o644, AT_SYMLINK_NOFOLLOW) == 0 else { throw .unreadable }
        let descriptor = open(target, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw .unreadable }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == candidate.received else { throw .unreadable }
        guard let cursor = try? SafeCursor.find(start: 0, cursor: candidate.received, read: { try ReadOnlyFile.read(descriptor, at: $0, count: $1) })
        else { throw .unreadable }
        guard ftruncate(descriptor, candidate.total) == 0 else { throw errno == ENOSPC || errno == EFBIG ? .noSpace : .unreadable }
        guard fsync(descriptor) == 0 else { throw .unreadable }
        return cursor
    }
}
