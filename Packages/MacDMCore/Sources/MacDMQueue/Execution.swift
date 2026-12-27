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

    let id: Job.ID
    let isMedia: Bool
    /// Wind-down of an earlier attempt that must finish first.
    let previous: Task<Void, Never>?
    var phase = Phase.preparing
    var stop: Stop?
    var pauseReason: PauseReason?
    var finished: FinishedDownload?
    var task: Task<Void, Never>?

    init(id: Job.ID, isMedia: Bool, previous: Task<Void, Never>?) {
        self.id = id
        self.isMedia = isMedia
        self.previous = previous
    }
}

extension QueueController {
    static var automaticRetryDelay: Duration { .seconds(300) }
    private static var maximumWarnings: Int { 50 }

    // MARK: Starting and stopping

    func launch(_ id: Job.ID) {
        guard let job = jobs[id] else { return }
        let run = Run(id: id, isMedia: job.kind != .http, previous: teardowns.removeValue(forKey: id))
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
                if run.isMedia { await media.pause(run.id) } else { await engine.pause(run.id) }
            case .cancel(let deletePartFile):
                if run.isMedia {
                    await media.cancel(run.id, deleteWorkingFiles: deletePartFile)
                } else {
                    await engine.cancel(run.id, deletePartFile: deletePartFile)
                }
                // Nothing more is wanted from the stream, so do not depend on it ending.
                run.task?.cancel()
            }
        }
    }

    /// Cancels a job for Remove or Restart and deletes what belongs to it. `job` is the job as it
    /// was; it may already be gone from the list.
    func discard(_ job: Job, deletePartFile: Bool) -> Task<Void, Never> {
        let id = job.id
        let run = runs[id]
        // A run that has reached the engine is cancelled by `halt`; everything else is cancelled below.
        let cancelledByRun = run?.phase == .starting || run?.phase == .downloading
        let stopping = run.map { stopRun($0, .cancel(deletePartFile: deletePartFile)) }
        let previous = stopping ?? teardowns[id]
        let task = Task {
            await previous?.value
            if !cancelledByRun {
                if job.kind == .http {
                    await engine.cancel(id, deletePartFile: deletePartFile)
                } else if job.kind != .torrent {  // torrent not wired yet (WP28)
                    await media.cancel(id, deleteWorkingFiles: deletePartFile)
                }
            }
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
        let run = Run(id: id, isMedia: jobs[id]?.kind != .http, previous: teardowns.removeValue(forKey: id))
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
        await run.previous?.value
        guard run.stop == nil, let job = jobs[run.id] else { return }

        guard let events = await openStream(run, job) else { return }
        for await event in events { handle(event, from: run) }

        guard runs[run.id] === run else { return }
        if let finished = run.finished {
            await runPostProcessing(run, partPath: finished.partPath)
        } else {
            finish(run)
            fail(run.id, JobError(code: "interrupted", message: "The download stopped unexpectedly."))
        }
    }

    private func openStream(_ run: Run, _ job: Job) async -> AsyncStream<JobEvent>? {
        if job.kind == .torrent {
            finish(run)
            fail(run.id, JobError(code: "torrentNotWired", message: "Torrent downloads are not connected yet (WP28)."))
            return nil
        }
        if run.isMedia, !environment.streamingVideo {
            finish(run)
            fail(run.id, .streamingUnavailable)
            return nil
        }
        if run.isMedia {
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
        if state == nil { createDestination(of: job) }
        var request = JobRequest(job: job)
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
        if case .hyperDM = job.origin { isWanted = true }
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
            applyProbe(probe, to: id)
        case .progress(let progress):
            guard var job = jobs[id] else { return }
            // Published as progress only: not worth a write to disk four times a second.
            job.receivedBytes = progress.received
            job.totalBytes = progress.total ?? job.totalBytes
            jobs[id] = job
            latestProgress[id] = progress
            emit(.progress(progress))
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
            applyContainer(of: finished, to: id)
            change(id) {
                $0.receivedBytes = finished.bytes
                $0.totalBytes = finished.bytes
                $0.lastError = nil
            }
            if jobs[id]?.status == .running { setStatus(id, .processing) }
            automaticallyRetried.remove(id)
            reschedule()
        case .failed(let error, let state):
            finish(run)
            if let state { change(id) { $0.receivedBytes = state.receivedBytes } }
            if let reason = Self.diskFull(error), jobs[id]?.status == .running {
                // Too little room to begin with is the same to the owner as running out on the way.
                wait(id, because: reason)
                return
            }
            fail(id, error.jobError())
            if error.isTransient { scheduleRetry(id) }
        case .metadata:
            break  // torrent not wired yet (WP28)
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
    private func finish(_ run: Run) {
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

    private func addWarning(_ text: String, to id: Job.ID) {
        change(id) {
            if !$0.warnings.contains(text), $0.warnings.count < Self.maximumWarnings { $0.warnings.append(text) }
        }
    }

    // MARK: Post-processing

    private func runPostProcessing(_ run: Run, partPath: String, adjust: (inout Job) -> Void = { _ in }) async {
        let id = run.id
        guard var job = jobs[id] else { return }
        adjust(&job)
        run.phase = .processing
        for await event in post.run(job, partPath: partPath) { handle(event, from: run) }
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
            $0.finalPath = result.finalPath
            $0.completedAt = result.completedAt ?? Date.now.roundedToMilliseconds
            $0.verification = result.verification
            $0.archiveSetID = result.archiveSetID ?? $0.archiveSetID
            for warning in result.warnings where !$0.warnings.contains(warning) { $0.warnings.append(warning) }
            $0.lastError = nil
        }
        setStatus(id, .completed)
    }

    // MARK: Failure

    func fail(_ id: Job.ID, _ error: JobError) {
        guard let job = jobs[id], job.status.canTransition(to: .failed) else { return }
        change(id) { $0.lastError = error }
        setStatus(id, .failed)
        reschedule()
    }

    /// One automatic retry, 5 minutes later, for a transient failure. The count is kept in memory only:
    /// after a relaunch the job is simply `failed`, and the owner's Retry allows one more.
    private func scheduleRetry(_ id: Job.ID) {
        guard jobs[id]?.status == .failed, !automaticallyRetried.contains(id) else { return }
        automaticallyRetried.insert(id)
        retries[id] = Task { [clock] in
            do { try await clock.sleep(for: Self.automaticRetryDelay) } catch { return }
            self.retry(id)
        }
    }

    private func retry(_ id: Job.ID) {
        guard !Task.isCancelled, !isShutDown else { return }
        retries[id] = nil
        guard jobs[id]?.status == .failed else { return }
        change(id) { $0.lastError = nil }
        setStatus(id, .queued)
        reschedule()
    }
}
