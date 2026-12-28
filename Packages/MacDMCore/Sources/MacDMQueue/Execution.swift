import Foundation
import MacDMModels

/// One attempt at a job, from launch to the end of post-processing. Only the queue actor touches it.
final class Run {
    enum Phase {
        /// Not yet asked the engine to start.
        case preparing
        /// Inside `Downloading.start`.
        case starting
        case downloading
        case processing
    }

    enum Stop: Equatable {
        case pause, quit
        case cancel(deletePartFile: Bool)
    }

    /// Who does the work.
    enum Backend {
        case http, media, torrent
        /// The engine, fetching the `.torrent` file that a torrent job is still missing.
        case torrentFile

        init(_ job: Job?) {
            self = switch job?.kind {
            case .hls, .dash: .media
            case .torrent: job?.torrent == nil ? .torrentFile : .torrent
            case .http, nil: .http
            }
        }

        var usesEngine: Bool { self == .http || self == .torrentFile }
    }

    let id: Job.ID
    let backend: Backend
    /// Wind-down of an earlier attempt that must finish first.
    let previous: Task<Void, Never>?
    var phase = Phase.preparing
    /// For torrents.
    let start = Latch()
    var stop: Stop?
    var pauseReason: PauseReason?
    var finished: FinishedDownload?
    var task: Task<Void, Never>?
    /// `.progress` events so far.
    var ticks = 0

    init(id: Job.ID, backend: Backend, previous: Task<Void, Never>?) {
        self.id = id
        self.backend = backend
        self.previous = previous
    }
}

/// The automatic retries of a failure that may pass (spec/04 section 2).
enum RetryPlan {
    static let maximum = 15

    /// Before the retry with this number, counted from 1: 5 s, then twice as long each time, and
    /// never more than 10 minutes. All 15 take an hour and a half.
    static func delay(before attempt: Int) -> Duration {
        .seconds(min(600, 5 << min(max(attempt - 1, 0), 7)))
    }
}

extension QueueController {
    private static var maximumWarnings: Int { 50 }

    // MARK: Starting and stopping

    func launch(_ id: Job.ID) {
        guard let job = jobs[id] else { return }
        let run = Run(id: id, backend: Run.Backend(job), previous: teardowns.removeValue(forKey: id))
        runs[id] = run
        run.task = Task { await self.execute(run) }
    }

    /// Detaches `run` from its job and winds it down. Later events from it no longer change the status.
    @discardableResult
    func stopRun(_ run: Run, _ stop: Run.Stop) -> Task<Void, Never> {
        run.stop = stop
        runs[run.id] = nil
        // Read now: by the time the task runs, `execute` may have moved on and halted the run itself.
        let phase = run.phase
        let task = Task {
            await self.halt(run, during: phase)
            await run.task?.value
        }
        teardowns[run.id] = task
        return task
    }

    /// Tells whoever is working on a stopped run to stop. A run that is still starting is halted by
    /// `execute` once the start call returns.
    private func halt(_ run: Run, during phase: Run.Phase) async {
        guard let stop = run.stop else { return }
        switch phase {
        case .preparing, .starting:
            break
        case .processing:
            await post.cancel(run.id)
            // When quitting, a late `.done` is still wanted.
            if case .cancel = stop { run.task?.cancel() }
        case .downloading:
            switch stop {
            case .pause, .quit:
                switch run.backend {
                case .http, .torrentFile: await engine.pause(run.id)
                case .media: await media.pause(run.id)
                case .torrent: await torrents?.pause(run.id)
                }
            case .cancel(let deletePartFile):
                await cancel(run.id, run.backend, deletePartFile: deletePartFile)
                // Nothing more is wanted from the stream, so do not depend on it ending.
                run.task?.cancel()
            }
        }
    }

    private func cancel(_ id: Job.ID, _ backend: Run.Backend, deletePartFile: Bool) async {
        switch backend {
        case .http: await engine.cancel(id, deletePartFile: deletePartFile)
        // The `.torrent` file is not something the owner downloaded.
        case .torrentFile: await engine.cancel(id, deletePartFile: true)
        case .media: await media.cancel(id, deleteWorkingFiles: deletePartFile)
        case .torrent: await torrents?.cancel(id, deleteFiles: deletePartFile)
        }
    }

    /// Cancels a job for Remove or Restart and deletes what belongs to it. `job` is the job as it
    /// was; it may already be gone from the list.
    func discard(_ job: Job, deletePartFile: Bool) -> Task<Void, Never> {
        let id = job.id
        let run = runs[id]
        // A run that has reached the engine is cancelled by `halt`; everything else is cancelled below.
        let cancelledByRun = run?.phase == .starting || run?.phase == .downloading
        let stopping = run.map { stopRun($0, .cancel(deletePartFile: deletePartFile)) } ?? stopSeed(id)
        let previous = stopping ?? teardowns[id]
        let task = Task {
            await previous?.value
            if !cancelledByRun {
                await cancel(id, Run.Backend(job), deletePartFile: deletePartFile)
            }
            self.deleteTorrentFiles(of: job)
            self.deleteLeftovers(of: id, deletePartFile: deletePartFile)
        }
        teardowns[id] = task
        return task
    }

    private func deleteLeftovers(of id: Job.ID, deletePartFile: Bool) {
        // Removed with its part file kept, then inserted again (undo): the progress is still wanted.
        guard jobs[id] == nil || deletePartFile else { return }
        if deletePartFile, let path = (try? resumeStore.load(id))?.partPath { Self.deletePartFile(atPath: path) }
        resumeStore.delete(id)
        if jobs[id] == nil { try? secretStore.removeAll(forJob: id) }
    }

    /// A part file without progress would be left behind when the job starts in another folder.
    func forgetEmptyPart(of id: Job.ID) {
        let previous = teardowns[id]
        teardowns[id] = Task {
            await previous?.value
            guard let state = try? self.resumeStore.load(id), state.receivedBytes == 0 else { return }
            Self.deletePartFile(atPath: state.partPath)
            self.resumeStore.delete(id)
        }
    }

    /// The path comes from a file on disk, so only an absolute `.macdmpart` path is accepted, and
    /// `unlink` cannot take a directory with it.
    private static func deletePartFile(atPath path: String) {
        guard path.hasPrefix("/"), path.hasSuffix(FileName.partSuffix) else { return }
        _ = unlink(path)
    }

    /// Post-processing again for the part file of a checksum mismatch, this time without the
    /// expected hash, so that nothing is verified.
    func keep(_ id: Job.ID, partPath: String) {
        let run = Run(id: id, backend: Run.Backend(jobs[id]), previous: teardowns.removeValue(forKey: id))
        run.phase = .processing
        runs[id] = run
        change(id) { $0.lastError = nil }
        setStatus(id, .processing)
        addWarning("Kept although it does not match the SHA-256 you provided.", to: id)
        run.task = Task {
            await run.previous?.value
            guard run.stop == nil else { return }
            await self.runPostProcessing(run, partPath: partPath) { $0.expectedSHA256 = nil }
        }
    }

    // MARK: A run

    private func execute(_ run: Run) async {
        defer { run.start.open() }
        await run.previous?.value
        if let hash = jobs[run.id]?.torrent?.infoHash { await endPreview(hash) }
        guard run.stop == nil, let job = jobs[run.id] else { return }

        guard let events = await openStream(run, job) else { return }
        run.start.open()
        for await event in events {
            handle(event, from: run)
            if run.backend == .torrent { await followTorrent(run, event) }
        }

        guard runs[run.id] === run else { return }
        if run.backend == .torrentFile, let finished = run.finished {
            await openFetchedTorrent(run, finished)
            return
        }
        if let finished = run.finished {
            await runPostProcessing(run, partPath: finished.partPath, wasInPlace: finished.wasInPlace)
        } else {
            finish(run)
            fail(run.id, JobError(code: "interrupted", message: "The download stopped unexpectedly."))
        }
    }

    private func openStream(_ run: Run, _ job: Job) async -> AsyncStream<JobEvent>? {
        if job.kind == .torrent, torrents == nil {
            finish(run)
            fail(run.id, .torrentsUnavailable)
            return nil
        }
        if run.backend == .torrent {
            createDestination(of: job)
            var copy = job
            copy.speedLimit = jobLimit(job)
            run.phase = .downloading
            applyEngineSettings()
            return torrents?.start(copy, resume: true)
        }
        if run.backend == .media, !environment.streamingVideo {
            finish(run)
            fail(run.id, .streamingUnavailable)
            return nil
        }
        if run.backend == .media {
            var copy = job
            copy.connectionPolicy = connectionPolicy(for: job)
            copy.speedLimit = jobLimit(job)
            let selection = job.media ?? MediaSelection(container: settings.mediaContainer)
            run.phase = .downloading
            return media.start(copy, selection: selection, resume: nil)
        }

        let state: ResumeState?
        do {
            state = try resumeStore.load(job.id)
        } catch {
            // Never start from zero over progress that cannot be read; the owner chooses Restart.
            finish(run)
            fail(run.id, EngineError.resumeDataInvalid("The saved progress could not be read.").jobError())
            return nil
        }
        var request = JobRequest(job: job)
        if run.backend == .torrentFile {
            guard let folder = try? torrentFiles?.fetchDirectory() else {
                finish(run)
                fail(run.id, EngineError.diskError(errno: EIO).jobError())
                return nil
            }
            request.destinationDirectory = folder.path(percentEncoded: false)
        } else if state == nil {
            createDestination(of: job)
        }
        request.connectionPolicy = connectionPolicy(for: job)
        request.speedLimit = jobLimit(job)
        pushedPolicies[job.id] = request.connectionPolicy
        run.phase = .starting
        let events = await engine.start(request, resume: state)
        run.phase = .downloading
        if run.stop != nil {
            // Stopped while starting: the engine has the job now, so it can be told.
            await halt(run, during: .downloading)
        } else {
            applyEngineSettings()
        }
        return events
    }

    /// The default download folder and the folders of imported downloads are made when they are first
    /// needed (spec/03 section 2). A folder the owner chose and then deleted is not: the engine reports it.
    private func createDestination(of job: Job) {
        var isWanted = job.destinationDirectory == settings.downloadDirectory
        switch job.origin {
        case .hyperDM, .browserHistory, .otherApp: isWanted = true
        default: break
        }
        // A feed's own folder inside the default one.
        if case .feed = job.origin,
           (job.destinationDirectory as NSString).deletingLastPathComponent == settings.downloadDirectory { isWanted = true }
        guard isWanted, system.volumeAvailable(job.destinationDirectory) else { return }
        try? FileManager.default.createDirectory(atPath: job.destinationDirectory, withIntermediateDirectories: true)
    }

    private func handle(_ event: JobEvent, from run: Run) {
        let id = run.id
        guard runs[id] === run else {
            // The job was paused or the app is quitting; keep the last checkpoint's count.
            if case .metadata(let state) = event, run.stop == .pause || run.stop == .quit { takeTorrentState(state, for: id, isCurrent: false) }
            if case .paused(let state) = event, run.stop == .pause || run.stop == .quit, runs[id] == nil {
                change(id) {
                    $0.receivedBytes = state.receivedBytes
                    $0.totalBytes = state.total ?? $0.totalBytes
                }
            }
            return
        }
        guard run.finished == nil else { return }

        switch event {
        case .probed(let probe):
            if run.backend == .torrentFile {
                if let total = probe.total, total > TorrentLink.maximumFileSize { refuseTorrentFile(run) }
            } else if run.backend == .http, torrents != nil, TorrentLink.isTorrentType(probe.contentType),
                      probe.total ?? 0 <= TorrentLink.maximumFileSize {
                becomeTorrent(run)
            } else {
                applyProbe(probe, to: id)
            }
        case .progress(let progress):
            guard var job = jobs[id] else { return }
            if run.backend == .torrentFile, progress.received > TorrentLink.maximumFileSize { return refuseTorrentFile(run) }
            // Published as progress only: not worth a write to disk four times a second.
            job.receivedBytes = progress.received
            job.totalBytes = progress.total ?? job.totalBytes
            jobs[id] = job
            latestProgress[id] = progress
            emit(.progress(progress))
            if job.kind == .torrent { measuredTorrent(id) }
            summaryChanged()
        case .sourceChanged(let status):
            change(id) {
                if $0.sources.indices.contains(status.index) { $0.sources[status.index].state = status.state }
            }
        case .warning(.pausing(let reason)):
            run.pauseReason = reason
        case .warning(let warning):
            addWarning(warning.message, to: id)
        case .merging(let fraction):
            if jobs[id]?.status == .running { setStatus(id, .processing) }
            setActivity(id, JobActivity(stage: .merging, stageFraction: fraction))
            reschedule()
        case .paused(let state):
            engineDidPause(run, state)
        case .finished(let finished):
            run.finished = finished
            guard run.backend != .torrentFile else { return }
            applyContainer(of: finished, to: id)
            change(id) {
                $0.receivedBytes = finished.bytes
                $0.totalBytes = finished.bytes
                $0.lastError = nil
                // Already in place. Should the app stop before the rest is done, launch finds it there.
                if run.backend == .torrent { $0.finalPath = finished.partPath }
            }
            if jobs[id]?.status == .running { setStatus(id, .processing) }
            forgetRetries(id)
            reschedule()
        case .failed(let error, let state):
            finish(run)
            if let state { change(id) { $0.receivedBytes = state.receivedBytes } }
            if let reason = Self.diskFull(error), jobs[id]?.status == .running {
                // Too little room to begin with is the same to the owner as running out on the way.
                wait(id, because: reason)
                return
            }
            if error.isTransient, jobs[id]?.status == .running, let attempt = nextRetry(id) {
                waitToRetry(id, after: error, attempt: attempt)
                return
            }
            forgetRetries(id)
            fail(id, error.jobError())
        case .metadata(let state):
            takeTorrentState(state, for: id)
        }
    }

    /// The engine paused on its own, so the job waits for the cause to clear.
    private func engineDidPause(_ run: Run, _ state: ResumeState) {
        let id = run.id
        finish(run)
        change(id) {
            $0.receivedBytes = state.receivedBytes
            $0.totalBytes = state.total ?? $0.totalBytes
        }
        guard jobs[id]?.status == .running else {
            fail(id, JobError(code: "interrupted", message: "The download stopped unexpectedly."))
            return
        }
        if let reason = run.pauseReason {
            wait(id, because: reason)
        } else {
            setStatus(id, .paused)
            reschedule()
        }
    }

    private func wait(_ id: Job.ID, because reason: PauseReason) {
        hold(id, because: reason)
        setStatus(id, .waiting)
        setActivity(id, JobActivity(waitReason: engineHolds[id]))
        reschedule()
    }

    private static func diskFull(_ error: EngineError) -> PauseReason? {
        switch error {
        case .insufficientDiskSpace(let needed, let available): .diskFull(needed: needed, available: available)
        case .diskError(let code) where code == ENOSPC || code == EDQUOT: .diskError(errno: code)
        default: nil
        }
    }

    /// The run is over; a later attempt waits until its task has ended.
    func finish(_ run: Run) {
        runs[run.id] = nil
        teardowns[run.id] = run.task
    }

    private func applyProbe(_ probe: ProbeResult, to id: Job.ID) {
        guard let job = jobs[id] else { return }
        // A media job's probe describes a playlist, not the file being made.
        let name = job.explicitName || job.kind != .http ? job.name : FileName.sanitise(probe.fileName)
        change(id) {
            $0.name = name
            if $0.autoCategory { $0.category = .classify(fileName: name) }
            if let total = probe.total, total >= 0 { $0.totalBytes = total }
        }
        if name != job.name { assignArchiveSets(in: job.destinationDirectory) }
    }

    /// A stream may end up in another container than its name says, for example after the fallback
    /// from MP4 to MKV. Only the part file's own extension tells.
    private func applyContainer(of finished: FinishedDownload, to id: Job.ID) {
        guard let job = jobs[id], job.kind == .hls || job.kind == .dash,
              let container = MediaContainer(rawValue: (finished.partPath as NSString).pathExtension.lowercased()) else { return }
        let name = job.name as NSString
        let current = name.pathExtension.lowercased()
        guard current != container.rawValue else { return }
        // Anything else after a dot is part of the title.
        let isExtension = ["mp4", "mkv", "m4v", "mov", "webm"].contains(current)
        let fixed = FileName.sanitise("\(isExtension ? name.deletingPathExtension : job.name).\(container.rawValue)")
        change(id) {
            $0.name = fixed
            if $0.autoCategory { $0.category = .classify(fileName: fixed) }
        }
    }

    func addWarning(_ text: String, to id: Job.ID) {
        change(id) {
            if !$0.warnings.contains(text), $0.warnings.count < Self.maximumWarnings { $0.warnings.append(text) }
        }
    }

    // MARK: Post-processing

    private func runPostProcessing(_ run: Run, partPath: String, wasInPlace: Bool = false, adjust: (inout Job) -> Void = { _ in }) async {
        let id = run.id
        guard var job = jobs[id] else { return }
        adjust(&job)
        run.phase = .processing
        for await event in post.run(job, partPath: partPath, wasInPlace: wasInPlace) { handle(event, from: run) }
        guard runs[id] === run else { return }
        finish(run)
        fail(id, JobError(code: "postProcessingInterrupted", message: "The downloaded file could not be finished."))
        reschedule()
    }

    private func handle(_ event: PostEvent, from run: Run) {
        let id = run.id
        let isCurrent = runs[id] === run
        // While quitting, success still counts: the file is already in place.
        switch event {
        case .stage(let stage) where isCurrent:
            setActivity(id, JobActivity(stage: stage))
        case .fraction(let fraction) where isCurrent:
            setActivity(id, JobActivity(stage: activities[id]?.stage, stageFraction: fraction))
        case .warning(let text) where isCurrent:
            addWarning(text, to: id)
        case .done(let result) where isCurrent || run.stop == .quit:
            if isCurrent { finish(run) }
            complete(id, result)
            reschedule()
        case .failed(let error, let actual) where isCurrent:
            finish(run)
            if let actual { change(id) { $0.verification = .failed(actual: actual) } }
            fail(id, error)
            // The client goes on seeding by itself after a download.
            if run.backend == .torrent { tellTorrents { await $0.pause(id) } }
            reschedule()
        default:
            break
        }
    }

    /// Takes what post-processing decides. Everything else stays as the queue and owner left it.
    private func complete(_ id: Job.ID, _ result: Job) {
        guard jobs[id]?.status == .processing else { return }
        change(id) {
            $0.name = result.name
            if $0.autoCategory { $0.category = result.category }
            // Whether MacDM put the files of another app's torrent together itself.
            if case .otherApp = $0.origin, case .otherApp = result.origin { $0.origin = result.origin }
            $0.finalPath = result.finalPath
            $0.completedAt = result.completedAt ?? Date.now.roundedToMilliseconds
            $0.verification = result.verification
            $0.archiveSetID = result.archiveSetID ?? $0.archiveSetID
            $0.extraction = result.extraction ?? $0.extraction
            for warning in result.warnings where !$0.warnings.contains(warning) { $0.warnings.append(warning) }
            $0.lastError = nil
        }
        setStatus(id, .completed)
    }

    /// The app died after the file got its final name but before the list was saved. The sidecar is
    /// deleted right after the rename, so without this the whole file would be downloaded again.
    func finishInterruptedDownload(_ job: inout Job, knownFiles: Set<String>) {
        guard job.kind == .http, job.status == .queued, let size = job.totalBytes, let started = job.startedAt else { return }
        do { guard try resumeStore.load(job.id) == nil else { return } } catch { return }
        let destination = URL(filePath: job.destinationDirectory, directoryHint: .isDirectory)
        let folders = [destination] + Category.allCases.map { destination.appending(path: $0.folderName, directoryHint: .isDirectory) }
        for folder in folders {
            func path(_ name: String) -> String {
                folder.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
            }
            func isDownload(_ path: String) -> Bool {
                var info = stat()
                // The rename and the metadata set the change time, whatever date the file itself carries.
                return !knownFiles.contains(path) && lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                    && info.st_size == size && Double(info.st_ctimespec.tv_sec) >= started.timeIntervalSince1970.rounded(.down)
            }
            // The numbers are given out in order, so the first free name ends the search.
            let name = FileName.deduplicated(FileName.sanitise(job.name)) { candidate in
                var info = stat()
                let path = path(candidate)
                return lstat(path, &info) == 0 && !isDownload(path)
            }
            guard isDownload(path(name)) else { continue }
            job.status = .completed
            job.name = name
            job.finalPath = path(name)
            job.receivedBytes = size
            job.completedAt = Date.now.roundedToMilliseconds
            job.lastError = nil
            job.warnings.append("MacDM stopped before the steps after the download were done, such as extracting.")
            return
        }
    }

    // MARK: Failure

    func fail(_ id: Job.ID, _ error: JobError) {
        guard let job = jobs[id], job.status.canTransition(to: .failed) else { return }
        change(id) { $0.lastError = error }
        setStatus(id, .failed)
        reschedule()
    }

    /// The number of the retry that follows this failure, or nil when there have been enough. What
    /// arrived since the failure before shows that the server answers again, so the count starts
    /// anew: it is of failures in a row. It is kept in memory only: after a relaunch a download that
    /// waited to be tried again is simply queued.
    private func nextRetry(_ id: Job.ID) -> Int? {
        let received = jobs[id]?.receivedBytes ?? 0
        if let mark = retryMarks[id], received > mark { retryCounts[id] = nil }
        retryMarks[id] = received
        let attempt = (retryCounts[id] ?? 0) + 1
        guard attempt <= RetryPlan.maximum else { return nil }
        retryCounts[id] = attempt
        return attempt
    }

    /// The job waits, with the reason it failed for, and is queued again when the time has come.
    private func waitToRetry(_ id: Job.ID, after error: EngineError, attempt: Int) {
        let delay = RetryPlan.delay(before: attempt)
        let note = RetryNote(attempt: attempt, limit: RetryPlan.maximum,
                             date: Date.now.addingTimeInterval(Double(delay.components.seconds)).roundedToMilliseconds)
        change(id) { $0.lastError = error.jobError() }
        retries.removeValue(forKey: id)?.cancel()
        engineHolds[id] = .retry
        retryNotes[id] = note
        setStatus(id, .waiting)
        setActivity(id, JobActivity(waitReason: .retry, retry: note))
        retries[id] = Task { [clock] in
            do { try await clock.sleep(for: delay) } catch { return }
            self.retry(id)
        }
        reschedule()
    }

    private func retry(_ id: Job.ID) {
        guard !Task.isCancelled, !isShutDown else { return }
        retries[id] = nil
        guard jobs[id]?.status == .waiting, engineHolds[id] == .retry else { return }
        engineHolds[id] = nil
        retryNotes[id] = nil
        change(id) { $0.lastError = nil }
        reschedule()
    }
}
