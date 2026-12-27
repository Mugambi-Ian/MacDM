import Foundation
import MacDMEngine
import MacDMModels
import Synchronization

/// One job from its manifest to the merged file (spec/08 sections 3.4 and 3.5). Knows no manifest
/// format: `ManifestFormat` says what to fetch and how the pieces are put together.
actor MediaRun {
    enum Ending: Sendable, Equatable {
        case finished(FinishedDownload)
        /// The owner or the queue asked.
        case paused
        case pausing(PauseReason)
        case failed(EngineError)
        case cancelled(deleteWorkingFiles: Bool)
    }

    static let sampleInterval: Duration = .milliseconds(250)
    static let checkpointInterval: Duration = .seconds(2)
    static let refreshInterval: Duration = .seconds(60)
    static let offlineLimit: Duration = .seconds(30)
    static let startConnections = 8
    static let maximumConnections = 16
    /// A piece that comes back broken this often is not going to get better.
    static let maximumFaults = 3

    private let job: Job
    private let requested: MediaSelection
    private let given: MediaResumeState?
    private let environment: MediaEnvironment
    private let settings: Settings
    private let directory: WorkingDirectory
    private let events: AsyncStream<JobEvent>.Continuation

    private var ending: Ending?
    private var main: Task<Void, Never>?

    // Set while pieces are fetched.
    private var session: FetchSession?
    private var loader: ManifestLoader?
    private var selection = MediaSelection()
    private var book: PieceBook?
    private var pace = FetchPace(policy: .fixed(1), start: 1, now: .zero)
    private var workers: [Int: Worker] = [:]
    private var nextWorker = 0
    private let counter = Counter()
    private var validators: [URL: (validator: String?, total: Int64?)] = [:]
    private var refresh: Task<Void, Never>?
    private var lastRefresh: Duration?
    private var hasDeliveredSinceRefresh = false
    private var lastActivity: Duration = .zero
    private var offlineSince: Duration?
    private var startedAt: Duration = .zero
    private var lastCheckpoint: Duration = .zero
    private var isDirty = false
    /// At most one at a time, so that an older state never replaces a newer one.
    private var saving: Task<Void, Never>?
    private var averageSpeed = 0.0

    private struct Worker {
        enum Phase { case fetching, backingOff }
        var task: Task<Void, Never>?
        var openedAt: Duration
        var requestedAt: Duration
        var phase = Phase.fetching
        var piece: PieceBook.Reference?
        var failures = 0
    }

    /// Bytes as they arrive, counted on the connections' own queues.
    private final class Counter: Sendable {
        private struct Counts {
            var total: Int64 = 0
            var partial: [PieceBook.Reference: Int64] = [:]
        }
        private let counts = Mutex(Counts())

        func add(_ count: Int, to piece: PieceBook.Reference) {
            counts.withLock {
                $0.total += Int64(count)
                $0.partial[piece, default: 0] += Int64(count)
            }
        }
        func end(_ piece: PieceBook.Reference) { counts.withLock { $0.partial[piece] = nil } }
        var total: Int64 { counts.withLock { $0.total } }
        var partial: [PieceBook.Reference: Int64] { counts.withLock { $0.partial } }
    }

    private struct PauseError: Error { var reason: PauseReason }

    init(job: Job, selection: MediaSelection, resume: MediaResumeState?, environment: MediaEnvironment, events: AsyncStream<JobEvent>.Continuation) {
        self.job = job
        requested = selection
        given = resume
        self.environment = environment
        settings = environment.settings()
        directory = WorkingDirectory(paths: environment.paths, job: job.id)
        self.events = events
    }

    // MARK: - Control

    /// `onEnd` runs before the last event is sent, so that the job can be started again on seeing it.
    func start(onEnd: @escaping @Sendable () -> Void) {
        guard main == nil else { return }
        main = Task { await self.run(onEnd: onEnd) }
    }

    /// Returns when nothing of the job is running any more.
    func stop(_ ending: Ending) async {
        if case .finished = self.ending {} else if self.ending == nil || isCancel(ending) { self.ending = ending }
        main?.cancel()
        await main?.value
    }

    /// Records finished pieces now instead of within the next two seconds. The job goes on.
    func recordProgress() async {
        guard ending == nil else { return }
        await checkpoint()
    }

    private func isCancel(_ ending: Ending) -> Bool { if case .cancelled = ending { true } else { false } }

    // MARK: - Life cycle

    private func run(onEnd: @Sendable () -> Void) async {
        do {
            if ending == nil {
                let finished = try await produce()
                if ending == nil { ending = .finished(finished) }
            }
        } catch let error as EngineError {
            ending = ending ?? .failed(error)
        } catch let pause as PauseError {
            ending = ending ?? .pausing(pause.reason)
        } catch is ManifestLoader.Offline {
            ending = ending ?? .pausing(.networkUnavailable)
        } catch let failure as Merger.Failure {
            ending = ending ?? .failed(.mergeFailed(detail: failure.detail))
        } catch is CancellationError {
            ending = ending ?? .paused
        } catch {
            ending = ending ?? diskEnding(error)
        }
        await stopWorkers()
        let ending = self.ending ?? .paused
        if case .cancelled(let deletes) = ending {
            if deletes {
                while let saving { await saving.value }
                // Nothing may be written into the folder again.
                isDirty = false
                Self.deleteFiles(directory)
            } else {
                await checkpoint()
            }
        } else if case .finished = ending {} else {
            await checkpoint()
        }

        onEnd()
        switch ending {
        case .finished(let finished): events.yield(.finished(finished))
        case .paused: events.yield(.paused(resumeState()))
        case .pausing(let reason):
            events.yield(.warning(.pausing(reason)))
            events.yield(.paused(resumeState()))
        case .failed(let error): events.yield(.failed(error, book == nil ? nil : resumeState()))
        case .cancelled: break
        }
        events.finish()
    }

    /// Everything the job has put on the disk, except a file already handed over and renamed.
    static func deleteFiles(_ directory: WorkingDirectory) {
        WorkingDirectory.deleteOutput(directory.loadMerged()?.path)
        directory.forgetMerged()
        WorkingDirectory.deleteOutput(directory.loadRecipe()?.output)
        directory.removeAll()
    }

    /// The queue keeps counts only; the pieces are in `state.json`.
    private func resumeState() -> ResumeState {
        let received = book?.received ?? max(0, job.receivedBytes)
        let known = book == nil ? job.totalBytes : book?.total
        let total = max(known ?? received, received)
        return ResumeState(jobID: job.id, partPath: "", total: known.map { max($0, received) }, segments: [Segment(start: 0, end: total, cursor: received)],
                           sources: job.sources.prefix(1).map { SourceResume(originalURL: $0.url) })
    }

    private func produce() async throws -> FinishedDownload {
        WorkingDirectory.removeStaleMarkers(environment.paths)
        if let merged = directory.loadMerged() {
            // The app stopped between the merge and post-processing.
            directory.removeAll()
            return finished(merged)
        }
        guard let url = job.primaryURL, url.isWebURL else { throw EngineError.invalidURL }
        guard let ffmpeg = await MediaTools.ffmpeg(environment.tools, settings: settings) else { throw EngineError.ffmpegMissing }
        try checkDestination()
        let saved: MediaResumeState?
        if let given {
            try WorkingDirectory.check(given, job: job.id)
            saved = given
        } else {
            saved = try directory.loadState(for: job.id)
        }
        // Whatever an interrupted merge left behind is incomplete.
        if var recipe = directory.loadRecipe(), recipe.output != nil {
            WorkingDirectory.deleteOutput(recipe.output)
            recipe.output = nil
            try directory.save(recipe)
        }

        let recipe: MergeRecipe
        if let saved, let known = completeRecipe(saved) {
            recipe = known
        } else {
            recipe = try await download(url, saved: saved)
        }
        try Task.checkCancellation()
        return finished(try await merge(recipe, ffmpeg: ffmpeg))
    }

    private func finished(_ merged: MergedFile) -> FinishedDownload {
        FinishedDownload(jobID: job.id, partPath: merged.path, bytes: merged.bytes, finalURL: job.primaryURL,
                         averageBytesPerSecond: merged.averageBytesPerSecond)
    }

    private func checkDestination() throws {
        let path = job.destinationDirectory
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue { return }
        let parts = path.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])") {
            throw PauseError(reason: .volumeUnavailable)
        }
        throw EngineError.destinationMissing(path: path)
    }

    // MARK: - Saved progress

    /// What to merge when every wanted piece is on the disk already. The server is not asked.
    private func completeRecipe(_ saved: MediaResumeState) -> MergeRecipe? {
        guard isWanted(saved.selection), !saved.tracks.isEmpty, var recipe = directory.loadRecipe(),
              recipe.tracks.map(\.id) == saved.tracks.map(\.id) else { return nil }
        let sizes = saved.tracks.map { track in track.pieces.map { doneSize($0, in: track) } }
        guard sizes.allSatisfy({ !$0.contains(nil) }),
              zip(recipe.tracks, saved.tracks).allSatisfy({ $0.parts?.isValid(for: $1.pieces.count) ?? true }),
              recipe.tracks.allSatisfy({ !$0.isPlaylist || LocalPlaylist.problem($0.input, in: directory.url) == nil }) else { return nil }
        if recipe.container != .mkv || requested.container == .mkv { recipe.container = requested.container }
        selection = saved.selection
        let plan = MediaPlan(tracks: saved.tracks.map { track in
            TrackPlan(id: track.id, kind: track.kind, mediaSequence: track.mediaSequence, pieces: track.pieces.map {
                PiecePlan(url: URL(filePath: "/"), file: $0.file, duration: 0)
            }, assembly: .webVTT)
        }, duration: recipe.duration)
        book = PieceBook(plan: plan, sizes: sizes)
        return recipe
    }

    private func doneSize(_ piece: MediaPieceState, in track: MediaTrackState) -> Int64? {
        guard piece.isDone, let size = piece.size else { return nil }
        let path = directory.file("\(TrackPlan.folder(kind: track.kind, id: track.id))/\(piece.file)").path(percentEncoded: false)
        return WorkingDirectory.size(path) == size ? size : nil
    }

    private var isUnspecified: Bool { requested.videoID == nil && requested.audioIDs.isEmpty }

    /// Whether `selection` is what the owner wants. Without a choice, the one made earlier stands,
    /// even if the settings have changed since.
    private func isWanted(_ selection: MediaSelection) -> Bool {
        isUnspecified ? requested.subtitleIDs.isEmpty || requested.subtitleIDs == selection.subtitleIDs
            : selection.videoID == requested.videoID && selection.audioIDs == requested.audioIDs && selection.subtitleIDs == requested.subtitleIDs
    }

    // MARK: - Downloading

    private func download(_ url: URL, saved: MediaResumeState?) async throws -> MergeRecipe {
        let session = await environment.engine.makeFetchSession(request())
        let loader = ManifestLoader(session: session, retriesNetworkErrors: true)
        self.session = session
        self.loader = loader

        let document = try await loader.load(url)
        let format = try ManifestFormats.format(of: document)
        selection = requested
        if isUnspecified {
            if let saved, !saved.tracks.isEmpty {
                selection.videoID = saved.selection.videoID
                selection.audioIDs = saved.selection.audioIDs
            } else {
                let manifest = try await format.inspect(document, settings: settings, loader: loader)
                let chosen = MediaDefaults.selection(for: manifest, settings: settings)
                selection.videoID = chosen.videoID
                selection.audioIDs = chosen.audioIDs
            }
        }
        let plan = try await format.plan(document, selection: selection, loader: loader)
        for text in Set(plan.warnings).sorted() { events.yield(.warning(.media(text))) }

        let sizes = try reconcile(plan, with: saved)
        let book = PieceBook(plan: plan, sizes: sizes)
        self.book = book
        let total = book.total
        if let total { try checkSpace(for: total - book.received, in: directory.url.deletingLastPathComponent().path(percentEncoded: false)) }
        events.yield(.probed(ProbeResult(fileName: job.name, total: total, isRanged: true, finalURL: document.url)))

        // The state is saved first: it is what marks the pieces as this job's.
        try directory.create()
        try directory.save(state(book))
        let recipe = try prepareFiles(plan)
        try await fetchKeys(plan.keys, loader)
        try await fetchPieces(session)
        await checkpoint()
        return recipe
    }

    private func request() -> JobRequest {
        var request = JobRequest(job: job)
        request.connectionPolicy = policy
        return request
    }

    private var policy: ConnectionPolicy {
        switch job.connectionPolicy {
        case .adaptive: .adaptive(max: min(job.connectionPolicy.maximum, Self.maximumConnections))
        case .fixed: .fixed(min(job.connectionPolicy.maximum, Self.maximumConnections))
        }
    }

    /// Sizes of the pieces that are kept. Tracks that are no longer wanted are deleted.
    private func reconcile(_ plan: MediaPlan, with saved: MediaResumeState?) throws -> [[Int64?]] {
        guard let saved else {
            // Files that no state accounts for prove nothing.
            directory.removeAll()
            return plan.tracks.map { Array(repeating: nil, count: $0.pieces.count) }
        }
        for track in saved.tracks where !plan.tracks.contains(where: { $0.id == track.id && $0.kind == track.kind }) {
            directory.remove(TrackPlan.folder(kind: track.kind, id: track.id))
        }
        return try plan.tracks.map { track in
            guard let old = saved.tracks.first(where: { $0.id == track.id && $0.kind == track.kind }) else {
                directory.remove(track.folder)
                return Array(repeating: nil, count: track.pieces.count)
            }
            guard old.mediaSequence == track.mediaSequence, old.pieces.map(\.file) == track.pieces.map(\.file) else { throw EngineError.manifestChanged }
            return zip(track.pieces, old.pieces).map { piece, state in
                guard let size = doneSize(state, in: old), piece.range.map({ $0.upperBound - $0.lowerBound == size }) ?? true else { return nil }
                return size
            }
        }
    }

    private func prepareFiles(_ plan: MediaPlan) throws -> MergeRecipe {
        var tracks: [MergeRecipe.Track] = []
        for track in plan.tracks {
            try directory.create(track.folder)
            var input: String
            var isPlaylist = false
            switch track.assembly {
            case .playlist(let text):
                input = "\(track.folder).m3u8"
                isPlaylist = true
                try Data(text.utf8).write(to: directory.file(input), options: .atomic)
            case .concatenation(let suffix): input = "\(track.folder).\(suffix)"
            case .webVTT: input = "\(track.folder).vtt"
            }
            tracks.append(MergeRecipe.Track(id: track.id, kind: track.kind, input: input, isPlaylist: isPlaylist, codecs: track.codecs,
                                            language: track.language, carriesAudio: track.carriesAudio, parts: track.parts.isEmpty ? nil : track.parts))
        }
        if let container = plan.container, container != selection.container {
            events.yield(.warning(.media("This stream does not fit into \(selection.container.rawValue.uppercased()), so it is saved as \(container.rawValue.uppercased()).")))
        }
        let recipe = MergeRecipe(tracks: tracks, container: plan.container ?? selection.container, duration: plan.duration)
        try directory.save(recipe)
        return recipe
    }

    /// Always fetched anew: which key is which can only be told from the playlist just read.
    private func fetchKeys(_ keys: [KeyPlan], _ loader: ManifestLoader) async throws {
        guard !keys.isEmpty else { return }
        try directory.create("keys")
        // A few at a time; there is normally one.
        try await withThrowingTaskGroup(of: (KeyPlan, Data).self) { group in
            var waiting = keys[...]
            func next() {
                guard let key = waiting.popFirst() else { return }
                group.addTask { (key, try await loader.fetch(key.url, limit: 4096).data) }
            }
            for _ in 0..<4 { next() }
            while let (key, data) = try await group.next() {
                guard data.count == key.size else { throw EngineError.manifestInvalid("a key of \(data.count) bytes") }
                try data.write(to: directory.file("keys/\(key.file)"), options: .atomic)
                next()
            }
        }
    }

    private func checkSpace(for needed: Int64, in folder: String) throws {
        try? FileManager.default.createDirectory(at: environment.paths.mediaDirectory, withIntermediateDirectories: true)
        guard let free = session?.freeSpace(folder), needed > free else { return }
        throw EngineError.insufficientDiskSpace(needed: needed, available: free)
    }

    // MARK: Supervising

    private func fetchPieces(_ session: FetchSession) async throws {
        let now = session.elapsed
        pace = FetchPace(policy: policy, start: Self.startConnections, now: now)
        startedAt = now
        lastActivity = now
        lastCheckpoint = now
        var lastSample = now
        var lastTotal = counter.total
        events.yield(.progress(progress(now)))
        while true {
            if let ending {
                await stopWorkers()
                throw ending == .paused ? CancellationError() as any Error : Stopped()
            }
            if book?.isComplete ?? true { break }
            let now = session.elapsed
            openWorkers(now)

            // Woken early when the last piece arrives; a tick otherwise.
            do { try await waitForTick(session) } catch { continueAfterCancel() }

            let time = session.elapsed
            let interval = time - lastSample
            // Woken early only to open connections or to end: progress is reported 4 times a second.
            guard interval >= Self.sampleInterval * 0.9 else { continue }
            if interval > .seconds(5) {
                // The Mac was asleep; that is not the server's silence.
                lastActivity += interval
                offlineSince = offlineSince.map { $0 + interval }
            }
            lastSample = time
            await session.refreshSpeedLimit()
            let total = counter.total
            let bytes = total - lastTotal
            lastTotal = total
            if bytes > 0 {
                lastActivity = time
                offlineSince = nil
            }
            let finished = finishedPieces
            finishedPieces = 0
            let work = book?.hasSmallPieces == true ? Int64(finished) << 20 : bytes
            pace.sample(bytes: bytes, work: work, over: interval, limited: noteLimiter(session), open: workers.count, now: time)
            checkHealth(time)
            events.yield(.progress(progress(time)))
            if time - lastCheckpoint >= Self.checkpointInterval {
                lastCheckpoint = time
                await checkpoint()
            }
        }
        let time = session.elapsed
        let seconds = (time - startedAt) / .seconds(1)
        averageSpeed = seconds > 0 ? Double(counter.total) / seconds : 0
        await stopWorkers()
        events.yield(.progress(progress(time)))
    }

    /// `ending` says why.
    private struct Stopped: Error {}

    private var finishedPieces = 0
    private var isLimited = false
    private var tick: Task<Void, any Error>?

    private func noteLimiter(_ session: FetchSession) -> Bool {
        isLimited = session.takeLimiterWait()
        return isLimited
    }

    private func waitForTick(_ session: FetchSession) async throws {
        try Task.checkCancellation()
        let sleep = Task { try await session.sleep(Self.sampleInterval) }
        tick = sleep
        // Cut short by `wake`, which is no error.
        await withTaskCancellationHandler { _ = await sleep.result } onCancel: { sleep.cancel() }
        try Task.checkCancellation()
    }

    private func wake() { tick?.cancel() }

    private func continueAfterCancel() { if ending == nil { ending = .paused } }

    private func checkHealth(_ now: Duration) {
        guard ending == nil else { return }
        if let offlineSince, now - offlineSince >= Self.offlineLimit { ending = .pausing(.networkUnavailable) }
        let isFetching = workers.values.contains { $0.phase == .fetching } || refresh != nil
        if !isFetching, now - lastActivity >= .seconds(settings.stallTimeout) { ending = .failed(.stalled) }
    }

    private func openWorkers(_ now: Duration) {
        guard refresh == nil, now >= pace.notBefore else { return }
        while workers.count < pace.target(at: now), book?.hasWaiting == true {
            // Claimed at once, so that the next turn sees what is left.
            guard let piece = book?.claim() else { return }
            let id = nextWorker
            nextWorker += 1
            workers[id] = Worker(openedAt: now, requestedAt: now, piece: piece)
            workers[id]?.task = Task { await self.serve(id, first: piece) }
        }
    }

    private func stopWorkers() async {
        refresh?.cancel()
        for worker in workers.values { worker.task?.cancel() }
        for worker in workers.values { await worker.task?.value }
        await refresh?.value
        refresh = nil
    }

    // MARK: One connection

    private enum NextStep { case again, backOff(Duration), close }

    private func serve(_ id: Int, first: PieceBook.Reference) async {
        guard let session else { return }
        let connection = session.makeConnection()
        var next: PieceBook.Reference? = first
        loop: while let piece = next {
            let step = await fetch(piece, id: id, over: connection)
            workers[id]?.piece = nil
            switch step {
            case .again: break
            case .backOff(let delay):
                workers[id]?.phase = .backingOff
                do { try await session.sleep(delay) } catch { break loop }
            case .close: break loop
            }
            next = nextPiece(id, session.elapsed)
        }
        connection.close()
        workers[id] = nil
        wake()
    }

    private func nextPiece(_ id: Int, _ now: Duration) -> PieceBook.Reference? {
        // One connection too many finishes its piece first: there is no way to continue half of one.
        guard ending == nil, refresh == nil, !Task.isCancelled, now >= pace.notBefore, workers.count <= pace.target(at: now),
              let piece = book?.claim() else { return nil }
        workers[id]?.piece = piece
        workers[id]?.phase = .fetching
        workers[id]?.requestedAt = now
        return piece
    }

    private func fetch(_ reference: PieceBook.Reference, id: Int, over connection: FetchConnection) async -> NextStep {
        guard let book, let session else { return .close }
        let piece = book.piece(reference)
        let track = book.track(reference)
        let file = directory.file("\(track.folder)/\(piece.file)").path(percentEncoded: false)
        let known = validators[piece.url]
        let limit = track.kind == .subtitle ? MediaLimits.subtitleBytes : MediaLimits.pieceBytes
        let result: Result<FetchReply, FetchFailure>
        do throws(FetchFailure) {
            result = .success(try await PieceFile.fetch(piece, over: connection, ifRange: piece.range == nil ? nil : known?.validator, limit: limit, to: file) { [counter] in
                counter.add($0, to: reference)
            })
        } catch { result = .failure(error) }
        counter.end(reference)

        let now = session.elapsed
        switch result {
        case .success(let reply):
            if piece.range != nil {
                // Read again: another range may have arrived first in the meantime.
                if let first = validators[piece.url] {
                    let isOther = (first.total != nil && reply.total != nil && first.total != reply.total)
                        || (first.validator != nil && reply.validator != nil && first.validator != reply.validator)
                    if isOther {
                        self.book?.giveBack(reference)
                        ending = ending ?? .failed(.manifestChanged)
                        return .close
                    }
                } else {
                    validators[piece.url] = (reply.validator, reply.total)
                }
            }
            self.book?.finish(reference, size: reply.bytes)
            finishedPieces += 1
            isDirty = true
            hasDeliveredSinceRefresh = true
            pace.delivered()
            workers[id]?.failures = 0
            if self.book?.isComplete == true { wake() }
            return .again
        case .failure(let failure):
            if isAbsent(piece, failure), FileManager.default.createFile(atPath: file, contents: nil) {
                self.book?.finish(reference, size: 0)
                isDirty = true
                if self.book?.isComplete == true { wake() }
                return .again
            }
            self.book?.giveBack(reference)
            guard ending == nil else { return .close }
            return settle(failure, reference, piece, id: id, now)
        }
    }

    /// Whether a last piece that was only calculated turns out not to exist. Some stores say 403 for
    /// that; it counts once other addresses have worked.
    private func isAbsent(_ piece: PiecePlan, _ failure: FetchFailure) -> Bool {
        guard piece.isOptional, ending == nil, case .http(let status, _) = failure else { return false }
        return status == 404 || (status == 403 && hasDeliveredSinceRefresh)
    }

    /// Decides what a failure means (spec/01 section 8).
    private func settle(_ failure: FetchFailure, _ reference: PieceBook.Reference, _ piece: PiecePlan, id: Int, _ now: Duration) -> NextStep {
        guard let session, let worker = workers[id] else { return .close }
        func retry() -> NextStep {
            workers[id]?.failures += 1
            return .backOff(session.backOff(attempt: worker.failures + 1))
        }
        func refused(_ retryAfter: Duration?) -> NextStep {
            let working = workers.count { $0.key != id && $0.value.phase == .fetching }
            if let ceiling = pace.refused(open: workers.count, working: working, requestedAt: worker.requestedAt, retryAfter: retryAfter,
                                          backOff: { session.backOff(attempt: $0) }, now: now) {
                events.yield(.warning(.connectionsRefused(host: piece.url.host() ?? "?", ceiling: ceiling)))
            }
            return .close
        }
        if failure.verdict == .offline { offlineSince = offlineSince ?? now } else { offlineSince = nil }

        switch failure.verdict {
        case .stop: return .close
        case .refused(let retryAfter): return refused(retryAfter)
        case .offline: return retry()
        case .retry:
            switch failure {
            case .endedEarly, .protocolViolation:
                if book?.fault(reference) ?? Self.maximumFaults >= Self.maximumFaults {
                    ending = .failed(failure.engineError(for: piece.url))
                    return .close
                }
            case .transport(let code) where code == URLError.cannotConnectToHost.rawValue:
                // A new connection turned away while others are served.
                if now - worker.openedAt < .seconds(10), workers.contains(where: { $0.key != id && $0.value.phase == .fetching }), hasDeliveredSinceRefresh {
                    return refused(nil)
                }
            default: break
            }
            return retry()
        case .expired: return expired(failure, piece, reference, now)
        case .fatal:
            ending = .failed(failure == .resourceChanged ? .manifestChanged : failure.engineError(for: piece.url))
            return .close
        case .disk(let code):
            ending = diskEnding(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
            return .close
        }
    }

    // MARK: Expired addresses

    /// Section 3.4 point 6: the playlist may lead to fresh addresses. At most once a minute.
    private func expired(_ failure: FetchFailure, _ piece: PiecePlan, _ reference: PieceBook.Reference, _ now: Duration) -> NextStep {
        // Renewed while this request was under way.
        if refresh != nil { return .close }
        if book?.piece(reference).url != piece.url { return .again }
        if let last = lastRefresh, now - last < Self.refreshInterval {
            guard hasDeliveredSinceRefresh else {
                ending = .failed(failure.engineError(for: piece.url))
                return .close
            }
            return .backOff(last + Self.refreshInterval - now)
        }
        lastRefresh = now
        hasDeliveredSinceRefresh = false
        refresh = Task { await self.renewAddresses() }
        return .close
    }

    private func renewAddresses() async {
        defer {
            refresh = nil
            wake()
        }
        guard let url = job.primaryURL, let loader else { return }
        do {
            await loader.forget()
            let document = try await loader.load(url)
            let plan = try await ManifestFormats.format(of: document).plan(document, selection: selection, loader: loader)
            guard ending == nil else { return }
            guard book?.renew(plan) == true else { return ending = .failed(.manifestChanged) }
            validators = [:]
            events.yield(.warning(.linkRefreshed(host: document.url.host() ?? "?")))
        } catch is CancellationError {
        } catch is ManifestLoader.Offline {
            ending = ending ?? .pausing(.networkUnavailable)
        } catch {
            ending = ending ?? .failed(error as? EngineError ?? .manifestInvalid("it could not be read again"))
        }
    }

    // MARK: - Disk

    private func diskEnding(_ error: any Error) -> Ending {
        let code = (error as? POSIXError)?.code.rawValue
            ?? ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? Int32(truncatingIfNeeded: $0.code) : nil }
            ?? ((error as NSError).domain == NSPOSIXErrorDomain ? Int32(truncatingIfNeeded: (error as NSError).code) : EIO)
        switch code {
        case ENOSPC, EDQUOT:
            let needed = (book?.total ?? 0) - (book?.received ?? 0)
            return .pausing(.diskFull(needed: max(0, needed), available: session?.freeSpace(directory.path) ?? 0))
        case EACCES, EPERM, EROFS: return .failed(.permissionDenied(path: directory.path))
        default: return .pausing(.diskError(errno: code))
        }
    }

    private func state(_ book: PieceBook) -> MediaResumeState {
        MediaResumeState(jobID: job.id, selection: selection, tracks: book.states())
    }

    /// The pieces it names were made durable before they got their names.
    private func checkpoint() async {
        while let saving { await saving.value }
        guard isDirty else { return }
        let task = Task {
            await self.saveState()
            // Here and not by the caller: whoever waited must find it gone.
            self.saving = nil
        }
        saving = task
        await task.value
    }

    private func saveState() async {
        guard isDirty, let book else { return }
        isDirty = false
        let state = state(book)
        do { try await onDisk { [directory] in try directory.save(state) } } catch {
            isDirty = true
            // The older state stays valid; it only claims less.
            mediaLog.error("saving the progress failed: \(error.localizedDescription, privacy: .public)")
            if case .pausing(let reason) = diskEnding(error), case .diskFull = reason { ending = ending ?? .pausing(reason) }
        }
    }

    // MARK: - Merging

    private func merge(_ saved: MergeRecipe, ffmpeg: String) async throws -> MergedFile {
        var recipe = saved
        events.yield(.merging(fraction: nil))
        try await assemble(&recipe)
        let size = book?.received ?? 0
        if let free = session?.freeSpace(job.destinationDirectory), size > free { throw PauseError(reason: .diskFull(needed: size, available: free)) }

        let merger = Merger(ffmpeg: ffmpeg, directory: directory.url)
        do {
            return try await merge(recipe, into: recipe.container, merger)
        } catch let failure as Merger.Failure where failure.detail.contains("No space left on device") {
            throw PauseError(reason: .diskFull(needed: size, available: session?.freeSpace(job.destinationDirectory) ?? 0))
        } catch let failure as Merger.Failure where failure.isIncompatible && recipe.container == .mp4 {
            events.yield(.warning(.media("This video does not fit into MP4, so it was saved as MKV.")))
            return try await merge(recipe, into: .mkv, merger)
        }
    }

    private func merge(_ recipe: MergeRecipe, into container: MediaContainer, _ merger: Merger) async throws -> MergedFile {
        var recipe = recipe
        let output: String
        do { output = try OutputFile.create(for: job.name, container: container, in: job.destinationDirectory) } catch {
            switch error.code {
            case .EACCES, .EPERM, .EROFS: throw EngineError.permissionDenied(path: job.destinationDirectory)
            default: throw error
            }
        }
        var isKept = false
        defer { if !isKept { WorkingDirectory.deleteOutput(output) } }
        recipe.output = output
        try directory.save(recipe)

        let duration = recipe.duration
        let events = self.events
        let last = Mutex(ContinuousClock.now - .seconds(1))
        let seconds = try await merger.merge(recipe, container: container, to: output) { time in
            let now = ContinuousClock.now
            let isDue = last.withLock { last in
                guard now - last >= .milliseconds(250) else { return false }
                last = now
                return true
            }
            if isDue, duration > 0 { events.yield(.merging(fraction: min(1, time / duration))) }
        }
        try await onDisk { try OutputFile.sync(output) }
        guard let bytes = WorkingDirectory.size(output), bytes > 0 else { throw Merger.Failure(isIncompatible: false, detail: "ffmpeg wrote nothing") }
        // ffmpeg passes over what it cannot read and still reports success.
        if duration > 1, let seconds, seconds < duration * 0.9 {
            events.yield(.warning(.media("The saved video is shorter than the stream: \(Int(seconds)) of \(Int(duration)) seconds.")))
        }
        // From here on the file is complete, even if a pause comes in between.
        let merged = MergedFile(path: output, bytes: bytes, averageBytesPerSecond: averageSpeed)
        try directory.saveMerged(merged)
        isKept = true
        directory.removeAll()
        return merged
    }

    /// Builds the inputs that are single files. Subtitles that cannot be used are left out.
    private func assemble(_ recipe: inout MergeRecipe) async throws {
        var unusable: Set<String> = []
        let directory = directory
        try checkSpaceForAssembly(recipe)
        for track in recipe.tracks where !track.isPlaylist {
            try Task.checkCancellation()
            let folder = TrackPlan.folder(kind: track.kind, id: track.id)
            guard let files = book?.states().first(where: { $0.id == track.id && $0.kind == track.kind })?.pieces.map({ directory.file("\(folder)/\($0.file)") }) else { continue }
            let target = directory.file(track.input)
            if track.kind == .subtitle {
                let isUsable = try await onDisk { try Assembly.joinSubtitles(files, parts: track.parts ?? [], into: target) }
                if !isUsable {
                    unusable.insert(track.id)
                    events.yield(.warning(.media("The subtitles “\(track.language ?? track.id)” could not be read and were left out.")))
                }
            } else {
                var rest = files[...]
                for (index, part) in (track.parts ?? [MediaPart(pieces: files.count, start: 0)]).enumerated() {
                    let target = track.parts == nil ? target : directory.file(track.input(part: index))
                    try await concatenate(Array(rest.prefix(part.pieces)), into: target)
                    rest = rest.dropFirst(part.pieces)
                }
            }
        }
        recipe.tracks.removeAll { $0.kind == .subtitle && unusable.contains($0.id) }
    }

    /// In steps, so that a pause or cancel need not wait for gigabytes to be copied.
    private func concatenate(_ files: [URL], into target: URL) async throws {
        try await onDisk { try Assembly.concatenate([], into: target) }
        for start in stride(from: 0, to: files.count, by: 16) {
            try Task.checkCancellation()
            try await onDisk { try Assembly.append(files[start..<min(files.count, start + 16)], to: target) }
        }
    }

    /// Tracks that are appended piece by piece exist twice for a while, and in parts three times.
    private func checkSpaceForAssembly(_ recipe: MergeRecipe) throws {
        let ids = Set(recipe.tracks.filter { !$0.isPlaylist && $0.kind != .subtitle }.map { "\($0.kind.rawValue) \($0.id)" })
        let bytes = book?.states().filter { ids.contains("\($0.kind.rawValue) \($0.id)") }.flatMap(\.pieces).reduce(0) { $0 + ($1.size ?? 0) } ?? 0
        let needed = bytes * (recipe.partCount > 1 ? 2 : 1)
        guard needed > 0, let free = session?.freeSpace(directory.url.deletingLastPathComponent().path(percentEncoded: false)), needed > free else { return }
        throw PauseError(reason: .diskFull(needed: needed, available: free))
    }

    // MARK: - Progress

    private func progress(_ now: Duration) -> JobProgress {
        guard let book else { return JobProgress(jobID: job.id, received: 0, total: nil) }
        let partial = counter.partial
        let received = book.received + partial.values.reduce(0, +)
        let total = book.total.map { max($0, received) }
        let speed = pace.bytesPerSecond
        var eta: Duration?
        if let total, speed > 1, now - startedAt >= .seconds(3) { eta = .seconds(min(Double(total - received) / speed, 1e12)) }
        let active = workers.values.count { $0.phase == .fetching }
        let host = job.primaryURL?.host()?.lowercased() ?? "?"
        return JobProgress(jobID: job.id, received: received, total: total, bytesPerSecond: speed, eta: eta, connectionsActive: active,
                           connectionsTarget: pace.target(at: now), resumable: true, segments: book.snapshots(partial: partial),
                           sources: [SourceStatus(index: 0, host: host, state: .ok, bytes: received, bytesPerSecond: speed, connections: active)],
                           limiterActive: isLimited)
    }
}

/// Blocking file work away from the threads that tasks share.
func onDisk<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try work() }) }
    }
}

enum MediaTools {
    /// A path set by the owner is used or nothing is: quietly running another ffmpeg would hide a typing error.
    static func ffmpeg(_ tools: any ToolLocating, settings: Settings) async -> String? {
        let preferred = settings.ffmpegPath
        guard let found = await tools.locate(.ffmpeg, preferredPath: preferred.isEmpty ? nil : preferred) else { return nil }
        return preferred.isEmpty || found.path == preferred ? found.path : nil
    }
}

enum PieceFile {
    /// Fetches into `<file>.tmp` and gives it its name once every byte is durable, so a piece is
    /// there in full or not at all.
    static func fetch(_ piece: PiecePlan, over connection: FetchConnection, ifRange: String?, limit: Int64, to file: String,
                      onBytes: @escaping @Sendable (Int) -> Void) async throws(FetchFailure) -> FetchReply {
        let temporary = file + ".tmp"
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .disk(errno: errno) }
        let reply: FetchReply
        do throws(FetchFailure) {
            reply = try await connection.write(piece.url, range: piece.range, ifRange: ifRange, limit: limit, to: descriptor, onBytes: onBytes)
        } catch {
            close(descriptor)
            unlink(temporary)
            throw error
        }
        let code = try? await onDisk { () -> Int32 in
            defer { close(descriptor) }
            if fcntl(descriptor, F_BARRIERFSYNC) != 0, fsync(descriptor) != 0 { return errno }
            return rename(temporary, file) == 0 ? 0 : errno
        }
        guard code == 0 else {
            unlink(temporary)
            throw .disk(errno: code ?? EIO)
        }
        return reply
    }
}

enum OutputFile {
    /// Reserves `<name>.macdmpart.<container>`; a name that is taken gets a number. ffmpeg then
    /// overwrites this empty file and never anybody else's.
    static func create(for name: String, container: MediaContainer, in directory: String) throws(POSIXError) -> String {
        var stem = FileName.sanitise(name)
        if ["mp4", "mkv"].contains((stem as NSString).pathExtension.lowercased()) { stem = (stem as NSString).deletingPathExtension }
        while stem.utf8.count > 220 { stem.removeLast() }
        let folder = URL(filePath: directory, directoryHint: .isDirectory)
        for number in 0..<10_000 {
            let file = "\(stem)\(number > 0 ? " (\(number))" : "")\(WorkingDirectory.partMark)\(container.rawValue)"
            let path = folder.appending(path: file, directoryHint: .notDirectory).path(percentEncoded: false)
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if descriptor >= 0 {
                close(descriptor)
                return path
            }
            if errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw POSIXError(.EEXIST)
    }

    static func sync(_ path: String) throws {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_BARRIERFSYNC) == 0 || fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

enum Assembly {
    static let maximumSubtitleBytes = 64 << 20

    static func concatenate(_ files: [URL], into target: URL) throws {
        guard FileManager.default.createFile(atPath: target.path(percentEncoded: false), contents: nil) else { throw POSIXError(.EIO) }
        try append(files[...], to: target)
    }

    static func append(_ files: ArraySlice<URL>, to target: URL) throws {
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        try output.seekToEnd()
        for file in files {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            while let data = try autoreleasepool(invoking: { try input.read(upToCount: 1 << 20) }), !data.isEmpty { try output.write(contentsOf: data) }
        }
    }

    /// False when they are not WebVTT, or are absurdly long.
    static func joinSubtitles(_ files: [URL], parts: [MediaPart] = [], into target: URL) throws -> Bool {
        var joiner = WebVTTJoiner()
        var total = 0
        let offsets = parts.flatMap { Array(repeating: Int(($0.start * 1000).rounded()), count: $0.pieces) }
        for (index, file) in files.enumerated() {
            let data = try Data(contentsOf: file)
            total += data.count
            guard total <= maximumSubtitleBytes, joiner.add(data, offset: index < offsets.count ? offsets[index] : 0) else { return false }
        }
        guard !joiner.isEmpty else { return false }
        try Data(joiner.text.utf8).write(to: target)
        return true
    }
}
