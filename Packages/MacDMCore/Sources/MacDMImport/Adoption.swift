import Foundation
import MacDMModels

/// Why a partial download is not continued. The job is then imported to start from the beginning.
struct AdoptionRefusal: Error, Equatable {
    var reason: String

    static let noPartialFile = AdoptionRefusal(reason: "No partial file")
    static let hyperDMRunning = AdoptionRefusal(reason: "Quit Hyper Download Manager to carry over partial downloads")
    static let unrecognised = AdoptionRefusal(reason: "The progress file is in a format MacDM does not recognise")
    static let otherAddress = AdoptionRefusal(reason: "The progress file belongs to a different address")
    static let sizeMismatch = AdoptionRefusal(reason: "The partial file does not have the expected size")
    static let stillChanging = AdoptionRefusal(reason: "The partial file was changed a moment ago")
    static let tooLittle = AdoptionRefusal(reason: "Too little was downloaded to be worth continuing")
    static let noValidator = AdoptionRefusal(reason: "The server gave HyperDM no way to confirm the file is unchanged")
    static let noBrowserValidator = AdoptionRefusal(reason: "The server gave the browser no way to confirm the file is unchanged")
    static let unknownSize = AdoptionRefusal(reason: "The browser did not know the size of the whole file")
    static let ambiguous = AdoptionRefusal(reason: "More than one partial file belongs to this address")
    static let unreadable = AdoptionRefusal(reason: "The partial file could not be read")
    static let insideHyperDM = AdoptionRefusal(reason: "The partial file is in Hyper Download Manager's own folder")
    static let needsCopy = AdoptionRefusal(reason: "This disk cannot clone files, and a full copy was not chosen")
    static let noSpace = AdoptionRefusal(reason: "There is not enough free space to copy the partial file")
    static let notRequested = AdoptionRefusal(reason: "Continuing partial downloads was turned off")
    static let notSaved = AdoptionRefusal(reason: "The progress could not be saved")
}

/// Finds HyperDM's partial files and checks that they can be trusted (spec/03 sections 5.1 and 5.2).
struct PartialFinder {
    static let scanLimit = 500
    static let minimumProgress: Int64 = 1 << 20
    static let quietSeconds: TimeInterval = 5

    var hooks: ImportHooks
    var hyperDMDirectory: URL
    /// Parsed `.meta` files by folder, so that many jobs in one folder read them once.
    private var scanned: [String: [(path: String, meta: HyperDMMeta)]] = [:]

    init(hooks: ImportHooks, hyperDMDirectory: URL) {
        self.hooks = hooks
        self.hyperDMDirectory = hyperDMDirectory
    }

    mutating func find(_ job: MappedJob.Original) throws(AdoptionRefusal) -> (candidate: AdoptionCandidate, warnings: [String]) {
        let paths = try locate(job)
        guard !isInsideHyperDM(job.directory) else { throw .insideHyperDM }
        let partial = try Partial(part: paths.part, meta: paths.meta, url: job.url, total: job.size, now: hooks.now())
        var warnings: [String] = []
        if !partial.meta.dest.isIdentical(to: job.directory + "/" + job.name) {
            warnings.append("The progress file names a different place for the finished file.")
        }
        let candidate = AdoptionCandidate(
            partFile: URL(filePath: paths.part, directoryHint: .notDirectory),
            metaFile: URL(filePath: paths.meta, directoryHint: .notDirectory), meta: partial.meta,
            recordedBytes: partial.meta.recordedBytes, needsFullCopy: !hooks.supportsCloning(job.directory))
        return (candidate, warnings)
    }

    /// MacDM's part file goes next to HyperDM's, and nothing may be written in HyperDM's data folder.
    private func isInsideHyperDM(_ directory: String) -> Bool {
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path(percentEncoded: false).lowercased() }
        let own = resolved(hyperDMDirectory).asAbsoluteDirectory ?? "/"
        let target = resolved(URL(filePath: directory, directoryHint: .isDirectory)).asAbsoluteDirectory ?? "/"
        return target == own || target.hasPrefix(own + "/")
    }

    private mutating func locate(_ job: MappedJob.Original) throws(AdoptionRefusal) -> (part: String, meta: String) {
        if job.name.isPlainFileName {
            let base = "\(job.directory)/\(job.name).\(HyperDMMeta.hash8(url: job.url))"
            if Self.isRegularFile(base + ".part"), Self.isRegularFile(base + ".meta") { return (base + ".part", base + ".meta") }
        }
        let matches = scan(job.directory).filter { $0.meta.url.isIdentical(to: job.url) && Self.isRegularFile(Self.partPath($0.path)) }
        let exact = matches.filter { $0.meta.dest.isIdentical(to: job.directory + "/" + job.name) }
        guard let match = exact.count == 1 ? exact.first : matches.first else { throw .noPartialFile }
        guard exact.count == 1 || matches.count == 1 else { throw .ambiguous }
        return (Self.partPath(match.path), match.path)
    }

    private mutating func scan(_ directory: String) -> [(path: String, meta: HyperDMMeta)] {
        if let known = scanned[directory] { return known }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasSuffix(".meta") }.sorted().prefix(Self.scanLimit)
        let found = names.compactMap { name -> (path: String, meta: HyperDMMeta)? in
            let path = directory + "/" + name
            guard let data = try? ReadOnlyFile(path: path).readAll(limit: HyperDMMeta.maximumFileSize),
                  let meta = try? HyperDMMeta.parse(data) else { return nil }
            return (path, meta)
        }
        scanned[directory] = found
        return found
    }

    private static func partPath(_ metaPath: String) -> String { metaPath.dropLast(5) + ".part" }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return !path.utf8.contains(0) && lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
}

/// An open partial download that passed checks A2 to A4, A6, and A7 and has a usable validator.
struct Partial {
    let part: ReadOnlyFile
    let meta: HyperDMMeta
    /// Strong or weak, well formed; the engine ignores weak ones.
    let etag: String?
    let lastModified: String?

    private let metaPath: String
    private let metaData: Data
    private let partIdentity: ReadOnlyFile.Identity
    private let metaIdentity: ReadOnlyFile.Identity

    init(part partPath: String, meta metaPath: String, url: String, total: Int64, now: Date) throws(AdoptionRefusal) {
        do {
            let metaFile = try ReadOnlyFile(path: metaPath)
            metaIdentity = try metaFile.identity()
            metaData = try metaFile.readAll(limit: HyperDMMeta.maximumFileSize)
            part = try ReadOnlyFile(path: partPath)
            partIdentity = try part.identity()
        } catch {
            throw (error as? ReadOnlyFile.Failure)?.code == EFBIG ? .unrecognised : .unreadable
        }
        self.metaPath = metaPath
        guard let meta = try? HyperDMMeta.parse(metaData) else { throw .unrecognised }
        self.meta = meta
        guard meta.url.isIdentical(to: url) else { throw .otherAddress }
        guard meta.total == total, partIdentity.size == total else { throw .sizeMismatch }
        // A date in the future counts as too recent.
        guard [partIdentity, metaIdentity].allSatisfy({ now.timeIntervalSince($0.modified) > PartialFinder.quietSeconds }) else {
            throw .stillChanging
        }
        guard meta.recordedBytes >= PartialFinder.minimumProgress else { throw .tooLittle }

        etag = meta.etag.flatMap { SavedValidator.isEntityTag($0) ? $0 : nil }
        lastModified = meta.lastModified.flatMap { SavedValidator.isHTTPDate($0) ? $0 : nil }
        guard SavedValidator.canConfirm(etag: etag, lastModified: lastModified) else { throw .noValidator }
    }

    /// Nothing has touched HyperDM's files since they were checked.
    func isUnchanged() -> Bool {
        guard let file = try? ReadOnlyFile(path: metaPath), (try? file.identity()) == metaIdentity,
              (try? file.readAll(limit: HyperDMMeta.maximumFileSize)) == metaData else { return false }
        return (try? part.identity()) == partIdentity
    }
}

/// What a server said to tell one version of a file from another.
enum SavedValidator {
    /// `"…"` or `W/"…"`. A malformed tag would make a server ignore the condition, or worse, break the request.
    static func isEntityTag(_ text: String) -> Bool {
        let quoted = text.hasPrefix("W/") ? text.dropFirst(2) : text[...]
        guard quoted.utf8.count > 2, quoted.first == "\"", quoted.last == "\"" else { return false }
        return quoted.dropFirst().dropLast().unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F && $0 != "\"" }
    }

    /// For example `Thu, 01 Jan 2026 00:00:00 GMT`.
    static func isHTTPDate(_ text: String) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: text) else { return false }
        return formatter.string(from: date) == text
    }

    /// A weak tag cannot be used in If-Range, so it proves nothing.
    static func canConfirm(etag: String?, lastModified: String?) -> Bool {
        (etag != nil && etag?.hasPrefix("W/") == false) || lastModified != nil
    }
}

/// Makes MacDM's own copy of a partial file and the resume state for it (spec/03 section 5.4).
struct Adopter {
    var hooks: ImportHooks
    var resumeStore: any ResumeStoring
    var isHyperDMRunning: @Sendable () async -> Bool

    struct Result {
        var job: Job
        var adoptedBytes: Int64
        var rewoundBytes: Int64
        /// To undo the adoption.
        var partPath: String
    }

    func adopt(_ job: Job, _ candidate: AdoptionCandidate, allowFullCopy: Bool,
               progress: @Sendable (Double) -> Void) async throws(AdoptionRefusal) -> Result {
        guard await !isHyperDMRunning() else { throw .hyperDMRunning }
        guard let source = job.sources.first?.url, job.totalBytes == candidate.meta.total else { throw .sizeMismatch }
        // The plan may be old, so everything is checked again. The meta is read before the clone is
        // made: the clone can then only hold more than the meta claims, never less.
        let partial = try Partial(part: candidate.partFile.path(percentEncoded: false),
                                  meta: candidate.metaFile.path(percentEncoded: false),
                                  url: candidate.meta.url, total: candidate.meta.total, now: hooks.now())
        let total = partial.meta.total

        let target = try await PartCopier(hooks: hooks).copy(
            partial.part, size: total, for: job, needsFullCopy: candidate.needsFullCopy, allowFullCopy: allowFullCopy, progress: progress)
        // From here on `target` is a file this method created, so it may delete it.
        do throws(AdoptionRefusal) {
            let segments = try secure(target, partial: partial)
            guard partial.isUnchanged() else { throw .stillChanging }
            guard await !isHyperDMRunning() else { throw .hyperDMRunning }

            let now = hooks.now().roundedToMilliseconds
            var state = ResumeState(
                jobID: job.id, partPath: target, total: total, etag: partial.etag, lastModified: partial.lastModified,
                segments: segments,
                sources: [SourceResume(originalURL: source, etag: partial.etag, lastModified: partial.lastModified)],
                updatedAt: now)
            let adopted = state.receivedBytes
            guard adopted > 0 else { throw .tooLittle }
            state.adoptedFrom = .hyperDM(metaPath: candidate.metaFile.path(percentEncoded: false), adoptedBytes: adopted, date: now)
            do {
                try resumeStore.save(state)
            } catch {
                resumeStore.delete(job.id)
                throw .notSaved
            }
            var job = job
            job.origin = .hyperDM(adopted: true)
            job.receivedBytes = adopted
            return Result(job: job, adoptedBytes: adopted, rewoundBytes: partial.meta.recordedBytes - adopted, partPath: target)
        } catch {
            unlink(target)
            throw error
        }
    }

    /// Checks the new file, finds the safe cursors in it, and makes it durable.
    private func secure(_ target: String, partial: Partial) throws(AdoptionRefusal) -> [Segment] {
        // A clone takes over the original's permissions, which may not allow writing.
        guard fchmodat(AT_FDCWD, target, 0o644, AT_SYMLINK_NOFOLLOW) == 0 else { throw .unreadable }
        let descriptor = open(target, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw .unreadable }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == partial.meta.total else { throw .unreadable }
        do {
            // Empty segments carry nothing and only get in the engine's way.
            let segments = try partial.meta.segments.filter { $0.start < $0.end }.map { segment in
                let cursor = try SafeCursor.find(start: segment.start, cursor: segment.cursor) {
                    try ReadOnlyFile.read(descriptor, at: $0, count: $1)
                }
                return Segment(start: segment.start, end: segment.end, cursor: cursor)
            }
            try Segment.validate(segments, total: partial.meta.total)
            guard fsync(descriptor) == 0 else { throw ReadOnlyFile.Failure(code: errno) }
            return segments
        } catch {
            throw .unreadable
        }
    }
}

/// Makes MacDM's part file from another program's partial file, which is only read.
struct PartCopier {
    var hooks: ImportHooks

    /// Returns the path of a new file next to where `job` will be. `size` is how much `source` holds.
    func copy(_ source: ReadOnlyFile, size total: Int64, for job: Job, needsFullCopy: Bool, allowFullCopy: Bool,
              progress: @Sendable (Double) -> Void) async throws(AdoptionRefusal) -> String {
        func path(_ attempt: Int) -> String {
            job.destinationDirectory + "/" + FileName.partFileName(for: job.name, attempt: attempt)
        }
        if !needsFullCopy {
            for attempt in 0..<1000 {
                let code = hooks.clone(source.descriptor, path(attempt))
                switch code {
                case 0: return path(attempt)
                case EEXIST: continue
                case ENOTSUP, EXDEV: break
                case ENOSPC, EDQUOT: throw .noSpace
                default: throw AdoptionRefusal(reason: "The partial file could not be cloned (error \(code))")
                }
                break
            }
        }
        guard allowFullCopy else { throw .needsCopy }
        guard let free = hooks.freeBytes(job.destinationDirectory), free > total else { throw .noSpace }
        for attempt in 0..<1000 {
            let descriptor = open(path(attempt), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                break
            }
            defer { close(descriptor) }
            do {
                try await copy(source, to: descriptor, total: total, progress: progress)
                return path(attempt)
            } catch {
                unlink(path(attempt))
                throw (error as? ReadOnlyFile.Failure)?.code == ENOSPC ? .noSpace : .unreadable
            }
        }
        throw AdoptionRefusal(reason: "The partial file could not be copied")
    }

    private func copy(_ source: ReadOnlyFile, to descriptor: Int32, total: Int64, progress: @Sendable (Double) -> Void) async throws {
        let chunk: Int64 = 4 << 20
        var offset: Int64 = 0
        var reported = 0.0
        progress(0)
        while offset < total {
            try Task.checkCancellation()
            let bytes = try source.read(at: offset, count: Int(min(chunk, total - offset)))
            var written = 0
            while written < bytes.count {
                let count = bytes[written...].withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, offset + Int64(written)) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ReadOnlyFile.Failure(code: errno)
                }
                written += count
            }
            offset += Int64(bytes.count)
            let fraction = Double(offset) / Double(total)
            if fraction - reported >= 0.01 || offset == total {
                reported = fraction
                progress(fraction)
            }
            await Task.yield()
        }
    }
}
