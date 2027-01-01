import Foundation
import MacDMModels
import os

/// Runs one job from probe to complete part file (spec/01).
///
/// Structure: `run` prepares, then supervises. Each connection has a task (`serve`) that claims a
/// segment, fetches it, and decides what an error means. The supervisor wakes every 250 ms, and
/// whenever something changed, to open and close connections, report progress, and checkpoint.
///
/// `@unchecked Sendable`: everything mutable is in `state`, protected by the job lock. The lock is
/// never held across a `pwrite`, a sleep, or an `await`; a bucket's lock may be taken inside it,
/// never the reverse.
final class JobRunner: @unchecked Sendable {
    struct Debt {
        var bucket: TokenBucket
        var ticket: TokenBucket.Ticket
    }

    static let sampleInterval: Duration = .milliseconds(250)
    /// So long between two samples means that the process did not run.
    static let suspensionInterval: Duration = .seconds(10)
    static let checkpointInterval: Duration = .seconds(2)
    static let restInterval: Duration = .seconds(60)
    static let offlineLimit: Duration = .seconds(30)
    /// How long a start waits for mirrors, so that connections can be spread from the beginning.
    static let mirrorGrace: Duration = .seconds(2)
    /// Seconds for which the number of connections a host was found to be worth is taken on trust.
    static let profileTrust: TimeInterval = 900
    /// How often in a row one request is asked again after a refusal that may be of our own making.
    static let maximumExcuses = 3

    let request: JobRequest
    private let environment: EngineEnvironment
    private let settings: EngineSettings
    private let sessions: SessionMaker
    private let clock: EngineClock
    private let globalLimit: TokenBucket
    private let jobLimit: TokenBucket
    private let state: OSAllocatedUnfairLock<JobState>
    private let events: AsyncStream<JobEvent>.Continuation
    private let wakeStream: AsyncStream<Void>
    private let wakeSignal: AsyncStream<Void>.Continuation
    /// Checkpoints run here one after the other, so an older state can never replace a newer one.
    private let disk = DispatchQueue(label: "local.macdm.engine.checkpoint", qos: .utility)
    private let main = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(request: JobRequest, resume: ResumeState?, environment: EngineEnvironment, clock: EngineClock,
         globalLimit: TokenBucket, speedLimit: Int64?, events: AsyncStream<JobEvent>.Continuation) {
        var request = request
        let settings = environment.settings()
        let setup = RequestSetup(request, environment: environment, settings: settings)
        request.sources = setup.sources
        self.request = request
        self.environment = environment
        self.settings = settings
        self.clock = clock
        self.globalLimit = globalLimit
        self.events = events
        sessions = setup.sessions
        jobLimit = TokenBucket(rate: speedLimit, now: clock.elapsed)
        (wakeStream, wakeSignal) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        var initial = JobState(requests: setup.requests,
                               controller: AdaptiveController(policy: request.connectionPolicy, start: 1, now: clock.elapsed()),
                               policy: request.connectionPolicy)
        initial.resumeOnStop = resume
        state = OSAllocatedUnfairLock(initialState: initial)
    }

    // MARK: - Control, from the engine

    /// `onEnd` runs before the last event is sent, so that the job can be started again on seeing it.
    func start(onEnd: @escaping @Sendable () async -> Void) {
        main.withLock { $0 = Task { await self.run(onEnd: onEnd) } }
    }

    /// Asks the job to stop and waits until it has: nothing is written afterwards.
    func stop(_ ending: Ending) async {
        end(ending)
        await main.withLock { $0 }?.value
    }

    func setSpeedLimit(_ limit: Int64?) { jobLimit.setRate(limit) }

    func setPolicy(_ policy: ConnectionPolicy) {
        let now = clock.elapsed()
        state.withLock { state in
            state.policy = policy
            state.controller.setPolicy(policy, now: now)
        }
        wake()
    }

    func resetStallTimer() {
        let now = clock.elapsed()
        state.withLock { state in
            state.lastActivity = now
            state.offlineSince = nil
        }
    }

    func checkpoint() async {
        guard state.withLock({ $0.part != nil }) else { return }
        await onDisk { self.checkpointNow() }
    }

    func progress() -> JobProgress {
        let now = clock.elapsed()
        return state.withLock { Self.progress($0, jobID: self.request.jobID, now: now) }
    }

    // MARK: - Life cycle

    private func end(_ ending: Ending) {
        state.withLock { $0.ending.settle(ending) }
        main.withLock { $0 }?.cancel()
        wake()
    }

    private func wake() { wakeSignal.yield() }

    private var isEnding: Bool { state.withLock { $0.ending != nil } }

    private func run(onEnd: @escaping @Sendable () async -> Void) async {
        do {
            try await prepare()
            await supervise()
        } catch let error as EngineError {
            state.withLock { $0.ending.settle(.failed(error)) }
        } catch let pause as PauseError {
            state.withLock { $0.ending.settle(.pausing(pause.reason)) }
        } catch {
            state.withLock { $0.ending.settle(.paused) }
        }
        await shutDown(onEnd: onEnd)
    }

    private struct PauseError: Error { var reason: PauseReason }

    private func shutDown(onEnd: @Sendable () async -> Void) async {
        // Nothing may write once the final state is taken, so wait for every connection first.
        let (connections, helpers) = state.withLock { state in
            state.isRunning = false
            return (Array(state.connections.values), Array(state.helpers.values))
        }
        for helper in helpers { helper.cancel() }
        for record in connections { record.connection.stop(); record.task?.cancel() }
        for record in connections { await record.task?.value }
        for helper in helpers { await helper.value }
        environment.hostBudget.leave(request.jobID)

        if state.withLock({ $0.part != nil && $0.ending != .cancelled(deletePartFile: true) }) {
            await onDisk {
                self.finishFile()
                self.checkpointNow(force: true)
            }
        }
        let now = clock.elapsed()
        let last = state.withLock { state in
            // After a failed fsync only the last durable state can be trusted.
            let resume = state.isDurabilityLost ? state.durable : state.resumeState(jobID: request.jobID)
            return (ending: state.ending ?? .paused, resume: resume, state: state)
        }
        // On the checkpoint queue, so that no late checkpoint meets a closed file or saves after this.
        await onDisk { self.state.withLock { state in
            defer { state.part = nil }
            return state.part
        }?.close() }

        var closing: [JobEvent] = []
        switch last.ending {
        case .finished:
            await saveHostProfile(last.state, now: now)
            let source = last.state.sources[last.state.reference]
            let seconds = (now - last.state.startedAt).seconds
            closing = [.finished(FinishedDownload(
                jobID: request.jobID, partPath: last.resume?.partPath ?? "", bytes: last.state.map.total ?? last.state.map.received,
                finalURL: source.final, lastModified: source.validators.lastModified, contentType: last.state.contentType,
                averageBytesPerSecond: seconds > 0 ? Double(last.state.written) / seconds : 0))]
        case .paused: closing = [.paused(last.resume ?? emptyResumeState())]
        case .pausing(let reason): closing = [.warning(.pausing(reason)), .paused(last.resume ?? emptyResumeState())]
        case .failed(let error): closing = [.failed(error, last.resume)]
        case .cancelled(let deletePartFile):
            if deletePartFile {
                if let path = last.resume?.partPath { PartFile.delete(path) }
                environment.resumeStore.delete(request.jobID)
            }
        }
        await onEnd()
        for event in closing { events.yield(event) }
        events.finish()
    }

    /// Paused before anything was created: nothing to continue, so the next start is a fresh one.
    private func emptyResumeState() -> ResumeState {
        ResumeState(jobID: request.jobID, partPath: "", total: nil, segments: [Segment(start: 0, end: SegmentMap.unknownEnd)],
                    sources: request.sources.map { SourceResume(originalURL: $0.url) })
    }

    private func saveHostProfile(_ last: JobState, now: Duration) async {
        guard let host = last.sources.first.map(\.host) else { return }
        let limit = last.hosts[host]
        let refused = limit?.everRefused ?? false
        var best = last.controller.best?.connections
        if case .fixed = last.policy { best = nil }
        // Also for a fixed number: the next download need not ask for what was refused.
        let ceiling = refused ? limit?.ceiling(at: now) : nil
        if let ceiling { best = min(best ?? ceiling, ceiling) }
        guard let best else { return }
        await environment.hostProfiles.save(HostProfile(host: host, bestConnections: best, sawRefusals: refused, refusedAbove: ceiling))
    }

    // MARK: - Preparing

    private func prepare() async throws {
        guard !request.sources.isEmpty, request.sources.allSatisfy({ $0.url.isWebURL }) else { throw EngineError.invalidURL }
        let saved = try usableResumeState()
        if let saved, saved.isComplete {
            // Everything is on the disk already: the app stopped between the end of the download and
            // post-processing. The link need not work any more.
            return try adoptComplete(saved)
        }
        let requests = state.withLock { $0.requests }
        let prober = Prober(requests: requests, sessions: sessions, clock: clock, jitter: environment.jitter)
        let sources = request.sources

        // Mirrors are probed at the same time as the primary.
        let usableMirrors = sources.indices.dropFirst().filter { index in
            if case .dead = sources[index].state { return false }
            return saved?.source(sources[index].url)?.isDead != true
        }
        let mirrorProbes = Dictionary(uniqueKeysWithValues: usableMirrors.map { index in
            (index, Task { try await prober.probe(sources[index].url, index: index) })
        })
        // Until the supervisor takes them over, every way out has to end them.
        var isHandedOver = false
        defer { if !isHandedOver { for probe in mirrorProbes.values { probe.cancel() } } }

        let probe = try await probeReference(prober, mirrors: mirrorProbes, saved: saved)
        try Task.checkCancellation()
        events.yield(.probed(probe))

        // A link that now leads to a sign-in page says nothing about the file.
        let savedName = saved.map { (($0.state.partPath as NSString).lastPathComponent as NSString).deletingPathExtension }
        let fileName = savedName ?? (request.name.isEmpty ? probe.fileName : request.name)
        if let known = saved?.state.total ?? request.expectedTotal, probe.isPage(insteadOf: known, name: fileName) {
            throw EngineError.linkExpired(host: probe.finalURL.displayHost)
        }

        var validators = probe.validators
        if let saved {
            guard probe.isRanged, probe.total == saved.state.total,
                  request.expectedTotal == nil || request.expectedTotal == probe.total else { throw EngineError.resourceChanged }
            let known = saved.validators(for: sources[probe.sourceIndex].url, isPrimary: probe.sourceIndex == 0)
            let comparison = known.compare(probe.validators)
            guard comparison != .different else { throw EngineError.resourceChanged }
            // Nothing to compare: look at the bytes themselves.
            if comparison == .unknown, try await !matchesSavedBytes(probe.finalURL, saved, requests: requests) {
                throw EngineError.resourceChanged
            }
            // Requests must carry the validator the saved bytes came with. The one just received would
            // always match, even if the file has changed.
            if saved.source(sources[probe.sourceIndex].url) != nil || saved.state.sources.isEmpty, known.ifRange != nil { validators = known }
        }

        let remaining = (probe.total ?? 0) - (saved?.state.receivedBytes ?? 0)
        let directory = saved.map { ($0.state.partPath as NSString).deletingLastPathComponent } ?? request.destinationDirectory
        if let free = environment.freeSpace(directory), probe.total != nil, remaining > free {
            throw EngineError.insufficientDiskSpace(needed: remaining, available: free)
        }
        let part = try saved?.part ?? createPartFile(probe)
        state.withLock { $0.part = part }
        if saved == nil, let total = probe.total {
            do throws(PartFile.Failure) { try part.setSize(total) } catch { throw startError(error, needed: total) }
        }

        let profile = await environment.hostProfiles.profile(forHost: probe.finalURL.hostKey)
        let now = clock.elapsed()
        let primaryValidators = validators
        state.withLock { state in
            state.isRanged = probe.isRanged
            state.contentType = probe.contentType
            state.fileName = fileName
            state.reference = probe.sourceIndex
            state.isAdoptedFrom = saved?.state.adoptedFrom
            state.sources = sources.enumerated().map { index, source in
                var runtime = SourceRuntime(index: index, role: index == 0 ? .primary : .mirror, original: source.url)
                if index == probe.sourceIndex {
                    runtime.final = probe.finalURL
                    runtime.validators = primaryValidators
                    runtime.phase = .ready
                } else if index == 0 {
                    runtime.phase = .dead(reason: "the link does not work")
                } else if mirrorProbes[index] == nil {
                    runtime.phase = .dead(reason: "dropped earlier")
                }
                return runtime
            }
            // What was learned a while ago is tried again; what was learned just now is taken as it is.
            let isOld = profile.map { Date.now.timeIntervalSince($0.lastUsed) > Self.profileTrust } ?? false
            state.controller = AdaptiveController(policy: state.policy, start: profile?.bestConnections ?? settings.adaptiveStart,
                                                  isRemembered: isOld, now: now)
            if let ceiling = profile?.refusedAbove { state.hosts[probe.finalURL.hostKey] = HostLimit(remembered: ceiling) }
            if let saved {
                state.map = SegmentMap(segments: saved.state.segments.map { segment in
                    var segment = segment
                    if !sources.indices.contains(segment.sourceIndex) { segment.sourceIndex = 0 }
                    return segment
                }, total: saved.state.total)
            } else {
                state.map = .plan(total: probe.total, isRanged: probe.isRanged, connections: state.controller.target)
            }
            if !probe.isRanged { state.controller.setPolicy(.fixed(1), now: now) }
            state.startedAt = now
            state.lastSample = now
            state.lastCheckpoint = now
            state.lastActivity = now
            state.isRunning = true
        }
        // The sidecar is what marks the part file as this job's.
        await onDisk { self.checkpointNow(force: true) }
        if !probe.isRanged { events.yield(.warning(.notResumable)) }
        if probe.isRanged, let total = probe.total, total > 0 {
            startMirrors(mirrorProbes.filter { $0.key != probe.sourceIndex }, total: total)
            isHandedOver = true
        } else {
            for index in mirrorProbes.keys where index != probe.sourceIndex { drop(index, "the download cannot be split") }
        }
    }

    /// The primary, or the first mirror that works if the primary is dead.
    private func probeReference(_ prober: Prober, mirrors: [Int: Task<ProbeResult, any Error>],
                                saved: SavedProgress?) async throws -> ProbeResult {
        do {
            return try await prober.probe(request.sources[0].url, index: 0)
        } catch EngineError.network(let code, _) where Transport.isOffline(code) {
            // Five tries in about 15 s. The queue starts the job again when the network is back.
            throw PauseError(reason: .networkUnavailable)
        } catch let error as EngineError {
            for index in mirrors.keys.sorted() {
                guard let probe = try? await mirrors[index]?.value, probe.isRanged else { continue }
                if let saved {
                    // Without the primary, only a mirror that was checked before can be trusted.
                    guard let known = saved.source(request.sources[index].url), probe.total == saved.state.total,
                          Validators(etag: known.etag, lastModified: known.lastModified).compare(probe.validators) == .same else { continue }
                }
                return probe
            }
            throw error
        }
    }

    private func createPartFile(_ probe: ProbeResult) throws -> PartFile {
        let directory = request.destinationDirectory
        guard Volume.exists(directory) else {
            if Volume.isUnmounted(directory) { throw PauseError(reason: .volumeUnavailable) }
            throw EngineError.destinationMissing(path: directory)
        }
        let explicit = request.explicitName && !request.name.isEmpty
        let name = explicit ? FileName.sanitise(request.name) : probe.fileName
        // A part file from an earlier start of this job is started over, not left behind.
        let previous = state.withLock { $0.resumeOnStop?.partPath }
            ?? (try? environment.resumeStore.load(request.jobID))?.partPath
        func folder(_ path: String) -> String { URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path }
        if let previous, folder((previous as NSString).deletingLastPathComponent) == folder(directory), let part = try? PartFile.openExisting(previous) {
            do throws(PartFile.Failure) { try part.setSize(0) } catch {
                part.close()
                throw startError(error, needed: probe.total ?? 0)
            }
            return part
        }
        do throws(PartFile.Failure) { return try PartFile.create(name: name, in: directory) } catch {
            throw startError(error, needed: probe.total ?? 0)
        }
    }

    private func startError(_ failure: PartFile.Failure, needed: Int64) -> any Error {
        let directory = request.destinationDirectory
        switch failure.code {
        case ENOSPC, EDQUOT:
            return EngineError.insufficientDiskSpace(needed: needed, available: environment.freeSpace(directory) ?? 0)
        case EACCES, EPERM, EROFS: return EngineError.permissionDenied(path: directory)
        case ENOENT, ENOTDIR: return EngineError.destinationMissing(path: directory)
        default: return EngineError.diskError(errno: failure.code)
        }
    }

    // MARK: Saved progress

    /// A resume state that has passed every check that needs no network, with its part file open.
    private struct SavedProgress {
        var state: ResumeState
        var part: PartFile

        var isComplete: Bool { state.adoptedFrom == nil && state.segments.allSatisfy(\.isComplete) }

        func source(_ url: URL) -> SourceResume? { state.sources.first { $0.originalURL == url } }

        func validators(for url: URL, isPrimary: Bool) -> Validators {
            let known = source(url).map { Validators(etag: $0.etag, lastModified: $0.lastModified) }
            if let known, known.ifRange != nil { return known }
            return Validators(etag: state.etag, lastModified: state.lastModified)
        }
    }

    /// nil: nothing worth continuing, start from the beginning.
    private func usableResumeState() throws -> SavedProgress? {
        var candidate = state.withLock { $0.resumeOnStop }
        if candidate == nil {
            // Never throw progress away silently. "Restart" deletes the sidecar first.
            do { candidate = try environment.resumeStore.load(request.jobID) } catch {
                throw EngineError.resumeDataInvalid("the saved progress cannot be read")
            }
            if let candidate { state.withLock { $0.resumeOnStop = candidate } }
        }
        guard let candidate else { return nil }
        func invalid(_ reason: String) -> EngineError { .resumeDataInvalid(reason) }

        guard candidate.version == ResumeState.currentVersion else { throw invalid("unknown version \(candidate.version)") }
        guard candidate.jobID == request.jobID else { throw invalid("it belongs to another download") }
        do { try Segment.validate(candidate.segments, total: candidate.total) } catch { throw invalid("segments: \(error)") }
        guard candidate.receivedBytes > 0 else { return nil }
        guard let total = candidate.total else { return nil }
        let part: PartFile
        do throws(PartFile.Failure) { part = try PartFile.openExisting(candidate.partPath) } catch {
            if Volume.isUnmounted((candidate.partPath as NSString).deletingLastPathComponent) {
                throw PauseError(reason: .volumeUnavailable)
            }
            if error.code == EACCES || error.code == EPERM { throw EngineError.permissionDenied(path: candidate.partPath) }
            throw invalid("the partial file cannot be opened (errno \(error.code))")
        }
        guard part.size == total else {
            part.close()
            throw invalid("the partial file has the wrong size")
        }
        // Owned from here on, so that every way out closes it.
        state.withLock { state in
            state.part = part
            state.map = SegmentMap(segments: candidate.segments, total: total)
            state.isRanged = true
            state.isAdoptedFrom = candidate.adoptedFrom
            state.durable = candidate
            state.isDurabilityLost = false
            state.sources = candidate.runtimes(for: request.sources)
        }
        return SavedProgress(state: candidate, part: part)
    }

    private func adoptComplete(_ saved: SavedProgress) throws {
        let now = clock.elapsed()
        state.withLock { state in
            state.startedAt = now
            state.ending.settle(.finished)
        }
    }

    /// Compares a stretch of the saved bytes with what `url` serves.
    private func matchesSavedBytes(_ url: URL, _ saved: SavedProgress, requests: RequestFactory) async throws -> Bool {
        try await matches(url, part: saved.part, segments: saved.state.segments, total: saved.state.total ?? 0, requests: requests)
    }

    private func matches(_ url: URL, part: PartFile, segments: [Segment], total: Int64, requests: RequestFactory) async throws -> Bool {
        guard let segment = segments.max(by: { $0.received < $1.received }), segment.received > 0 else { return true }
        let range = max(segment.start, segment.cursor - Sampler.length)..<segment.cursor
        guard let mine = part.read(range) else { return false }
        return try await sampler(requests).read(url, range: range, total: total) == mine
    }

    private func sampler(_ requests: RequestFactory) -> Sampler {
        Sampler(requests: requests, sessions: sessions, clock: clock, jitter: environment.jitter)
    }

    // MARK: - Supervising

    private func supervise() async {
        guard !isEnding else { return }
        let ticker = Task { [clock, wakeSignal] in
            while !Task.isCancelled {
                try? await clock.sleep(Self.sampleInterval)
                wakeSignal.yield()
            }
        }
        defer { ticker.cancel() }
        events.yield(.progress(progress()))
        wake()
        for await _ in wakeStream {
            let now = clock.elapsed()
            let isOver = state.withLock { state in
                if state.ending == nil, state.map.isComplete { state.ending = .finished }
                return state.ending != nil
            }
            if isOver { return }
            openConnections(now)
            if state.withLock({ now - $0.lastSample >= Self.sampleInterval }) { sample(now) }
        }
    }

    private func sample(_ now: Duration) {
        let (progress, isCheckpointDue) = state.withLock { state -> (JobProgress, Bool) in
            let interval = now - state.lastSample
            state.lastSample = now
            if interval >= Self.suspensionInterval {
                // The Mac was asleep, which says nothing about the server. This can run before the
                // queue hears that the Mac woke, and it may never hear of a brief wake.
                state.lastActivity = max(state.lastActivity, min(now, state.lastActivity + interval))
                state.offlineSince = state.offlineSince.map { min(now, $0 + interval) }
            }
            let bytes = state.written - state.sampledWritten
            state.sampledWritten = state.written
            state.meter.add(bytes: bytes, over: interval)
            for index in state.sources.indices {
                state.sources[index].meter.add(bytes: state.sources[index].bytes - state.sources[index].sampledBytes, over: interval)
                state.sources[index].sampledBytes = state.sources[index].bytes
            }
            state.limiterActive = state.limiterWaited
            state.limiterWaited = false
            share(&state, now)
            let ceiling = max(1, state.hostCeiling(now))
            // Once every request has its answer, what was refused is known and nothing more is asked for.
            if state.unanswered == 0 { state.controller.limit(to: max(ceiling, state.answered), now: now) }
            state.controller.sample(bytes: bytes, limited: state.limiterActive, open: state.connections.count, ceiling: ceiling, now: now)
            closeSurplus(&state, now)

            if let since = state.offlineSince, now - since >= Self.offlineLimit { state.ending.settle(.pausing(.networkUnavailable)) }
            let isWaiting = !state.connections.values.contains { $0.phase == .fetching }
            if isWaiting, now - state.lastActivity >= .seconds(settings.stallTimeout) { state.ending.settle(.failed(.stalled)) }

            let isDue = now - state.lastCheckpoint >= Self.checkpointInterval && !state.isCheckpointing
            if isDue {
                state.lastCheckpoint = now
                state.isCheckpointing = true
            }
            return (Self.progress(state, jobID: request.jobID, now: now), isDue)
        }
        events.yield(.progress(progress))
        if isCheckpointDue {
            disk.async {
                self.checkpointNow()
                self.state.withLock { $0.isCheckpointing = false }
            }
        }
        wake()
    }

    /// Tells the other downloads what this one has on each host, and learns what they leave.
    private func share(_ state: inout JobState, _ now: Duration) {
        let hosts = Set(state.sources.filter { $0.isUsable(now) }.map(\.host))
        var wants: [String: Int] = [:]
        for host in hosts {
            let open = state.openConnections(host: host)
            // With one host, all that is wanted goes there; with several, only what is there is known.
            wants[host] = hosts.count == 1 ? max(open, min(state.controller.target, state.hosts[host]?.ceiling(at: now) ?? .max)) : open
        }
        state.shares = environment.hostBudget.update(request.jobID, wants: wants)
    }

    /// The controller stepped down, the owner lowered the number, or another download wants its part.
    private func closeSurplus(_ state: inout JobState, _ now: Duration) {
        let kept = state.connections.values.filter { !$0.isSurplus }
        let wanted = min(state.controller.target, max(1, state.shareCeiling(now)))
        for record in kept.sorted(by: { $0.connection.id > $1.connection.id }).prefix(max(0, kept.count - wanted)) {
            state.connections[record.connection.id]?.isSurplus = true
            state.hosts[state.sources[record.source].host, default: HostLimit()].cutShort(now)
            record.connection.stop()
            record.task?.cancel()
        }
    }

    private func openConnections(_ now: Duration) {
        state.withLock { state in
            closeSurplus(&state, now)
            if state.pendingMirrors > 0, now - state.startedAt < Self.mirrorGrace { return }
            let wanted = state.wanted(now)
            let minSplit = state.minSplit
            var unanswered = state.unanswered
            let allowed = JobState.unansweredAllowed(answered: state.answered)
            while state.connections.count < wanted, unanswered < allowed,
                  state.ending == nil, state.map.hasWork(minSplit: minSplit),
                  let source = state.chooseSource(for: nil, now) {
                let id = state.nextConnection
                state.nextConnection += 1
                let connection = Connection(id: id, runner: self, requests: { [unowned self] in self.state.withLock { $0.requests } },
                                            sessions: sessions, clock: clock)
                var record = ConnectionRecord(connection: connection, source: source, openedAt: now)
                // Claimed at once, so that the next turn of this loop sees what is left.
                guard let plan = Self.claim(&state, connection: id, source: source, now: now) else {
                    connection.close()
                    return
                }
                record.phase = .fetching
                record.requestedAt = now
                record.task = Task { await self.serve(connection, first: plan) }
                state.connections[id] = record
                unanswered += 1
            }
        }
    }

    private static func claim(_ state: inout JobState, connection: SegmentMap.ConnectionID, source: Int, now: Duration) -> FetchPlan? {
        // A stream that cannot be continued starts from the first byte every time.
        if !state.isRanged { state.map.restartStream() }
        guard let entry = state.map.claim(for: connection, source: source, minSplit: state.minSplit) else { return nil }
        let runtime = state.sources[source]
        return FetchPlan(entry: entry.id, sourceIndex: source, url: runtime.url,
                         range: state.isRanged ? entry.segment.cursor..<entry.segment.end : nil,
                         total: state.map.total, validators: runtime.validators, isPrimary: source == state.reference,
                         excludesPages: WebPage.isExcluded(contentType: state.contentType, name: state.fileName))
    }

    // MARK: - Serving one connection

    private enum NextStep: Sendable {
        case again
        case backOff(Duration)
        case close
    }

    private func serve(_ connection: Connection, first: FetchPlan) async {
        var plan: FetchPlan? = first
        loop: while let current = plan {
            var outcome = await connection.fetch(current)
            if case .streamEnded(let isUnproven) = outcome {
                if isUnproven, await !connection.isStillOpen(current.url) {
                    // It seems to have been cut off. Better no file than a shortened one that looks
                    // complete.
                    outcome = .endedEarly
                } else {
                    state.withLock { $0.map.endStream() }
                    outcome = .finished
                }
            }
            switch settle(connection.id, current, outcome) {
            case .again: break
            case .backOff(let delay):
                wake()
                do { try await clock.sleep(delay) } catch { break loop }
            case .close: break loop
            }
            plan = nextPlan(connection.id)
        }
        connection.close()
        state.withLock { _ = $0.connections.removeValue(forKey: connection.id) }
        wake()
    }

    private func nextPlan(_ id: SegmentMap.ConnectionID) -> FetchPlan? {
        let now = clock.elapsed()
        return state.withLock { state in
            guard state.ending == nil, let record = state.connections[id], !record.isSurplus else { return nil }
            // Refused, and meanwhile the host is known to take no more than it has: not asked again.
            let host = state.sources[record.source].host
            if record.excuses > 0, state.openConnections(host: host) > state.room(on: host, now) { return nil }
            guard let source = state.chooseSource(for: record.source, now),
                  let plan = Self.claim(&state, connection: id, source: source, now: now) else { return nil }
            state.connections[id]?.source = source
            state.connections[id]?.phase = .fetching
            state.connections[id]?.requestedAt = now
            return plan
        }
    }

    /// Takes the segment back and decides what `outcome` means (spec/01 section 8).
    private func settle(_ id: SegmentMap.ConnectionID, _ plan: FetchPlan, _ outcome: FetchOutcome) -> NextStep {
        let now = clock.elapsed()
        return state.withLock { state in
            state.map.release(plan.entry, by: id)
            state.connections[id]?.phase = .idle
            guard state.ending == nil, let record = state.connections[id] else { return .close }
            let index = plan.sourceIndex
            let host = plan.url.hostKey

            switch outcome {
            case .stopped: return .close
            case .finished: return .again
            case .endedEarly, .streamEnded:
                if isCutOffForGood(&state, .protocolViolation(EngineError.brokenOff)) { return .close }
                return transient(&state, id, index, now)
            case .disk(let code):
                state.ending = .pausing(pauseReason(code, state))
                return .close
            case .resourceChanged:
                if plan.isPrimary { state.ending = .failed(.resourceChanged) } else { drop(&state, index, "it serves a different file") }
                return .close
            case .signInPage: return fatal(&state, plan, .linkExpired(host: plan.url.displayHost), now)
            case .tooManyRedirects: return fatal(&state, plan, .tooManyRedirects, now)
            case .protocolViolation(let detail):
                engineLog.error("protocol violation from \(host, privacy: .private): \(detail, privacy: .public)")
                state.sources[index].violations += 1
                if state.sources[index].violations >= 3 { return fatal(&state, plan, .protocolViolation(detail), now) }
                // With nowhere else to go, resting a minute would only delay the verdict.
                guard state.hasAlternative(to: index) else { return transient(&state, id, index, now) }
                rest(&state, index, now)
                return .close
            case .http(let status, let retryAfter):
                if status == 429 || status == 503 { return refused(&state, record, host, retryAfter, now) }
                if SourceFailure.isTransient(status: status) { return transient(&state, id, index, now) }
                return fatal(&state, plan, SourceFailure.error(status: status, host: plan.url.displayHost), now)
            case .transport(let code, let hadResponse, let wasThrottled):
                // The transport's idle timer also runs while the speed limit holds the connection back.
                if wasThrottled, code == URLError.timedOut.rawValue { return .again }
                if Transport.isOffline(code) { state.offlineSince = state.offlineSince ?? now } else { state.offlineSince = nil }
                guard Transport.isTransient(code) else {
                    return fatal(&state, plan, .network(code: code, host: plan.url.displayHost), now)
                }
                if hadResponse, !Transport.isOffline(code), isCutOffForGood(
                    &state, code == URLError.timedOut.rawValue ? .stalled : .protocolViolation(EngineError.brokenOff)) { return .close }
                if !hadResponse, isRefusal(code, state, record, host, now) { return refused(&state, record, host, nil, now) }
                return transient(&state, id, index, now)
            }
        }
    }

    /// Section 8.2: a file that has to start over each time is not tried for ever.
    private func isCutOffForGood(_ state: inout JobState, _ error: EngineError) -> Bool {
        guard !state.isRanged else { return false }
        state.brokenStreams += 1
        guard state.brokenStreams >= Prober.maximumAttempts else { return false }
        state.ending = .failed(error)
        return true
    }

    /// Section 6.3. Only when others get through: if nobody does, the host is down, not refusing.
    private func isRefusal(_ code: Int, _ state: JobState, _ record: ConnectionRecord, _ host: String, _ now: Duration) -> Bool {
        guard state.hosts[host]?.hasSucceeded == true, now - record.openedAt < .seconds(10),
              state.connections.values.contains(where: { $0.connection.id != record.connection.id && $0.phase == .fetching })
        else { return false }
        return Transport.isHandshake(code) || code == URLError.cannotConnectToHost.rawValue || code == URLError.networkConnectionLost.rawValue
    }

    private func refused(_ state: inout JobState, _ record: ConnectionRecord, _ host: String, _ retryAfter: Duration?, _ now: Duration) -> NextStep {
        var limit = state.hosts[host] ?? HostLimit()
        // The server may still be counting a connection we just closed. It needs a moment to see
        // that it is gone, and the same request may be asked a few times while it does.
        let isExcused = record.excuses > 0 ? record.excuses < Self.maximumExcuses : limit.excuse(now)
        if isExcused {
            state.hosts[host] = limit
            state.grantWait(retryAfter, now: now)
            let delay = max(retryAfter ?? .zero, .milliseconds(250) * (1 << record.excuses))
            state.connections[record.connection.id]?.excuses += 1
            state.connections[record.connection.id]?.phase = .backingOff
            return .backOff(delay)
        }
        // The connections that are being answered are what the host takes; this one is not among them.
        let working = state.connections.values.count {
            $0.connection.id != record.connection.id && $0.hasDelivered && state.sources[$0.source].host == host
        }
        let ceiling = limit.refuse(working: working, requestedAt: record.requestedAt, retryAfter: retryAfter,
                                   backOff: { BackOff.delay(attempt: $0, jitter: environment.jitter()) }, now: now)
        state.hosts[host] = limit
        if let ceiling {
            // Requests that were to be asked again belong to this refusal, and are not asked again.
            for (id, other) in state.connections where other.phase == .backingOff && other.excuses > 0 && state.sources[other.source].host == host {
                state.connections[id]?.isSurplus = true
            }
            state.grantWait(retryAfter, now: now)
            // Requests that are still under way may be answered, and those connections are kept.
            let fetching = state.connections.values.count { $0.phase == .fetching }
            state.controller.refused(allowed: max(state.hostCeiling(now), fetching, 1), now: now)
            events.yield(.warning(.connectionsRefused(host: URL(string: "http://\(host)")?.displayHost ?? host, ceiling: ceiling)))
        }
        return .close
    }

    private func nextDelay(_ state: inout JobState, _ id: SegmentMap.ConnectionID) -> Duration {
        state.connections[id]?.failures += 1
        state.connections[id]?.bytesSinceFailure = 0
        return BackOff.delay(attempt: state.connections[id]?.failures ?? 1, jitter: environment.jitter())
    }

    private func transient(_ state: inout JobState, _ id: SegmentMap.ConnectionID, _ index: Int, _ now: Duration) -> NextStep {
        state.sources[index].consecutiveErrors += 1
        if state.sources[index].consecutiveErrors >= 3, state.hasAlternative(to: index) {
            rest(&state, index, now)
            return .close
        }
        let delay = nextDelay(&state, id)
        state.connections[id]?.phase = .backingOff
        return .backOff(delay)
    }

    /// Quarantine (section 11 step 4).
    private func rest(_ state: inout JobState, _ index: Int, _ now: Duration) {
        state.sources[index].restingUntil = now + Self.restInterval
        state.sources[index].isOnProbation = true
        state.sources[index].consecutiveErrors = 0
        events.yield(.warning(.sourceQuarantined(host: state.sources[index].url.displayHost)))
        report(state, index, now)
    }

    /// The source refuses for good, unless its original link leads to a fresh address (section 8.3).
    private func fatal(_ state: inout JobState, _ plan: FetchPlan, _ error: EngineError, _ now: Duration) -> NextStep {
        let index = plan.sourceIndex
        let source = state.sources[index]
        // The address was replaced while this request was under way.
        if source.isResolving { return .close }
        if plan.url != source.url { return .again }
        guard let final = source.final, final != source.original else {
            kill(&state, index, error, now)
            return .close
        }
        if let last = source.lastResolve, now - last < Self.restInterval {
            guard source.hasDelivered else {
                kill(&state, index, error, now)
                return .close
            }
            // The renewed link worked and has expired again: renew it when that is allowed.
            state.sources[index].restingUntil = last + Self.restInterval
            return .close
        }
        state.sources[index].isResolving = true
        state.sources[index].lastResolve = now
        state.sources[index].hasDelivered = false
        help(&state) { await self.resolve(index, after: error) }
        return .close
    }

    private func kill(_ state: inout JobState, _ index: Int, _ error: EngineError, _ now: Duration) {
        state.sources[index].fatalError = error
        guard state.hasLivingSource else {
            state.ending.settle(.failed(state.sources.count == 1 ? error : .allSourcesDead))
            return
        }
        if index == state.reference {
            // The primary is never dropped while the job goes on; it is tried again later.
            rest(&state, index, now)
        } else {
            drop(&state, index, error.detail ?? error.code)
        }
    }

    private func drop(_ index: Int, _ reason: String) { state.withLock { drop(&$0, index, reason) } }

    private func drop(_ state: inout JobState, _ index: Int, _ reason: String) {
        if case .dead = state.sources[index].phase { return }
        state.sources[index].phase = .dead(reason: reason)
        events.yield(.warning(.mirrorDropped(host: state.sources[index].url.displayHost, reason: reason)))
        report(state, index, clock.elapsed())
        if !state.hasLivingSource { state.ending.settle(.failed(.allSourcesDead)) }
    }

    private func report(_ state: JobState, _ index: Int, _ now: Duration) {
        events.yield(.sourceChanged(Self.status(state, index, now)))
    }

    private func pauseReason(_ code: Int32, _ state: JobState) -> PauseReason {
        let directory = state.part.map { ($0.path as NSString).deletingLastPathComponent } ?? request.destinationDirectory
        switch code {
        case ENOSPC, EDQUOT:
            let needed = (state.map.total ?? state.map.received) - state.map.received
            return .diskFull(needed: needed, available: environment.freeSpace(directory) ?? 0)
        case _ where !Volume.exists(directory): return .volumeUnavailable
        default: return .diskError(errno: code)
        }
    }

    // MARK: - Helpers: re-resolve, mirrors, Update Link

    /// Runs `body` as part of the job: a stop cancels it and waits for it.
    private func help(_ state: inout JobState, _ body: @escaping @Sendable () async -> Void) {
        let id = state.nextHelper
        state.nextHelper += 1
        state.helpers[id] = Task {
            await body()
            self.state.withLock { _ = $0.helpers.removeValue(forKey: id) }
            self.wake()
        }
    }

    private func resolve(_ index: Int, after error: EngineError) async {
        let (requests, original, known, part, map, name, type) = state.withLock { state in
            (state.requests, state.sources[index].original, state.sources[index].validators, state.part, state.map, state.fileName, state.contentType)
        }
        let prober = Prober(requests: requests, sessions: sessions, clock: clock, jitter: environment.jitter)
        let verdict: Result<ProbeResult, EngineError>
        do {
            let probe = try await prober.probe(original, index: index)
            var isSame = probe.isRanged && probe.total == map.total
            if isSame {
                switch known.compare(probe.validators) {
                case .same: break
                case .different: isSame = false
                case .unknown:
                    if let part, let total = map.total {
                        isSame = try await matches(probe.finalURL, part: part, segments: map.snapshot, total: total, requests: requests)
                    }
                }
            }
            let isPage = probe.isPage(insteadOf: map.total, name: name, contentType: type)
            verdict = isSame ? .success(probe) : .failure(isPage ? .linkExpired(host: probe.finalURL.displayHost) : .resourceChanged)
        } catch let failure as EngineError {
            verdict = .failure(failure)
        } catch {
            return
        }
        let now = clock.elapsed()
        state.withLock { state in
            // "Update Link" may have been faster.
            guard state.sources[index].isResolving, state.sources[index].original == original else { return }
            state.sources[index].isResolving = false
            switch verdict {
            case .success(let probe):
                state.sources[index].final = probe.finalURL
                state.sources[index].violations = 0
                events.yield(.warning(.linkRefreshed(host: probe.finalURL.displayHost)))
                report(state, index, now)
            case .failure(.resourceChanged):
                if index == state.reference { state.ending.settle(.failed(.resourceChanged)) } else { drop(&state, index, "it serves a different file") }
            case .failure(.network):
                state.sources[index].lastResolve = nil
                state.sources[index].restingUntil = now + .seconds(5)
            case .failure(let failure):
                if case .linkExpired = failure { kill(&state, index, failure, now) } else { kill(&state, index, error, now) }
            }
        }
    }

    /// Section 11 steps 1 and 2: a mirror joins once its size and two samples match the primary's.
    private func startMirrors(_ probes: [Int: Task<ProbeResult, any Error>], total: Int64) {
        guard !probes.isEmpty else { return }
        state.withLock { state in
            state.pendingMirrors = probes.count
            let sampler = sampler(state.requests)
            let primary = state.sources[state.reference].url
            let samples = Task {
                var result: [Data] = []
                for range in Sampler.ranges(total: total) { result.append(try await sampler.read(primary, range: range, total: total)) }
                return result
            }
            for (index, probe) in probes {
                help(&state) {
                    let refusal = await withTaskCancellationHandler {
                        await self.check(index, probe, samples, sampler, total: total)
                    } onCancel: {
                        probe.cancel()
                        samples.cancel()
                    }
                    self.state.withLock { state in
                        state.pendingMirrors -= 1
                        if let refusal, state.ending == nil { self.drop(&state, index, refusal) }
                    }
                }
            }
        }
    }

    /// nil when the mirror may be used.
    private func check(_ index: Int, _ probe: Task<ProbeResult, any Error>, _ primary: Task<[Data], any Error>,
                       _ sampler: Sampler, total: Int64) async -> String? {
        do {
            let result = try await probe.value
            guard result.isRanged else { return "it does not support resume" }
            guard result.total == total else { return "its file has a different size" }
            let expected = try await primary.value
            for (range, sample) in zip(Sampler.ranges(total: total), expected) {
                // The samples are compared whole, which is stricter than comparing their hashes.
                guard try await sampler.read(result.finalURL, range: range, total: total) == sample else { return "it serves a different file" }
            }
            state.withLock { state in
                state.sources[index].final = result.finalURL
                state.sources[index].validators = result.validators
                state.sources[index].phase = .ready
                report(state, index, clock.elapsed())
            }
            return nil
        } catch let error as EngineError {
            return error.detail ?? error.code
        } catch {
            return "it could not be checked"
        }
    }

    /// "Update Link" (section 8.4). Throws and changes nothing if the new link is not the same file.
    func replaceSource(old: URL, new: URL) async throws {
        let old = old.separatingUserInfo().url
        let (new, authorization) = new.separatingUserInfo()
        guard new.isWebURL else { throw EngineError.invalidURL }
        let (known, isRunning, part, map) = state.withLock { state in
            (state.sources.first { $0.original == old }, state.isRunning, state.part, state.map)
        }
        guard isRunning, let known, let part else { throw EngineError.jobNotFound }
        let requests = state.withLock { $0.requests.movingSecrets(from: old, to: new, authorization: authorization) }
        let probe = try await Prober(requests: requests, sessions: sessions, clock: clock, jitter: environment.jitter,
                                     retriesNetworkErrors: false).probe(new, index: known.index)
        let isRanged = state.withLock { $0.isRanged }
        guard probe.total == map.total, probe.isRanged == isRanged else { throw EngineError.sourceMismatch }
        let comparison = known.validators.compare(probe.validators)
        guard comparison != .different else { throw EngineError.sourceMismatch }
        if comparison == .unknown, isRanged, let total = map.total,
           try await !matches(probe.finalURL, part: part, segments: map.snapshot, total: total, requests: requests) {
            throw EngineError.sourceMismatch
        }
        let isReplaced = state.withLock { state in
            guard state.isRunning, state.ending == nil, state.sources[known.index].original == old else { return false }
            state.requests = requests
            var source = SourceRuntime(index: known.index, role: known.role, original: new)
            source.final = probe.finalURL
            source.validators = probe.validators
            source.phase = .ready
            source.bytes = state.sources[known.index].bytes
            source.sampledBytes = state.sources[known.index].sampledBytes
            state.sources[known.index] = source
            report(state, known.index, clock.elapsed())
            return true
        }
        guard isReplaced else { throw EngineError.jobNotFound }
        await checkpoint()
        wake()
    }

    // MARK: - Data path, on a connection's delegate queue

    var isLimited: Bool { globalLimit.isLimited || jobLimit.isLimited }

    /// Writes `bytes` at the segment's cursor and only then moves the cursor. An outcome means the
    /// request is over.
    func write(_ bytes: UnsafeRawBufferPointer, _ plan: FetchPlan, connection id: SegmentMap.ConnectionID) -> (written: Int, outcome: FetchOutcome?) {
        let length = bytes.count
        let claim = state.withLock { state -> (part: PartFile, offset: Int64, count: Int)? in
            guard state.ending == nil, let part = state.part,
                  let place = state.map.beginWrite(plan.entry, by: id, count: length) else { return nil }
            return (part, place.offset, place.count)
        }
        guard let claim else { return (0, .stopped) }
        guard claim.count > 0 else { return (0, .finished) }

        let result = claim.part.write(UnsafeRawBufferPointer(rebasing: bytes[..<claim.count]), at: claim.offset)

        let now = clock.elapsed()
        let isComplete = state.withLock { state in
            let isComplete = state.map.endWrite(plan.entry, by: id, count: result.written)
            guard result.written > 0 else { return isComplete }
            let count = Int64(result.written)
            state.written += count
            state.lastActivity = now
            state.grantedWaits = 0
            state.offlineSince = nil
            state.sources[plan.sourceIndex].bytes += count
            state.connections[id]?.bytesSinceFailure += count
            if state.connections[id].map({ $0.failures > 0 && $0.bytesSinceFailure >= 1_048_576 }) == true { state.connections[id]?.failures = 0 }
            // An address that has been replaced says nothing about its successor.
            if state.sources[plan.sourceIndex].url == plan.url {
                state.sources[plan.sourceIndex].consecutiveErrors = 0
                state.sources[plan.sourceIndex].violations = 0
                state.sources[plan.sourceIndex].hasDelivered = true
                state.sources[plan.sourceIndex].fatalError = nil
                state.sources[plan.sourceIndex].isOnProbation = false
            }
            return isComplete
        }
        if let failure = result.failure { return (result.written, .disk(errno: failure.code)) }
        return (result.written, isComplete ? .finished : nil)
    }

    /// The present end of the plan's segment; it moves when the segment is split.
    func end(of plan: FetchPlan) -> Int64? { state.withLock { $0.map.entry(plan.entry)?.segment.end } }

    func responseAccepted(_ connection: Connection, _ plan: FetchPlan) {
        let now = clock.elapsed()
        let isFirst = state.withLock { state in
            let isFirst = state.connections[connection.id]?.hasDelivered == false
            state.connections[connection.id]?.hasDelivered = true
            state.connections[connection.id]?.excuses = 0
            let host = plan.url.hostKey
            state.hosts[host, default: HostLimit()].delivered(working: state.answered(host: host), now: now)
            return isFirst
        }
        // The next connections of a step wait for this answer.
        if isFirst { wake() }
    }

    /// The engine itself ends a response before its end.
    func cutShort(_ plan: FetchPlan) {
        let now = clock.elapsed()
        state.withLock { $0.hosts[plan.url.hostKey, default: HostLimit()].cutShort(now) }
    }

    func charge(_ count: Int) -> [Debt] {
        [jobLimit, globalLimit].compactMap { bucket in bucket.charge(count).map { Debt(bucket: bucket, ticket: $0) } }
    }

    func didWaitForLimit() { state.withLock { $0.limiterWaited = true } }

    // MARK: - Disk, on `disk`

    private func onDisk(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            disk.async {
                work()
                continuation.resume()
            }
        }
    }

    /// Section 9.1. The order is what makes a crash harmless: copy the cursors, make the bytes below
    /// them durable, and only then save the copy.
    private func checkpointNow(force: Bool = false) {
        let (part, copy, written) = state.withLock { state in
            (state.isDurabilityLost ? nil : state.part, state.resumeState(jobID: request.jobID), state.written)
        }
        guard let part, let copy else { return }
        guard force || state.withLock({ $0.savedAtWritten != written || $0.durable?.sources != copy.sources }) else { return }
        do throws(PartFile.Failure) { try part.sync() } catch {
            engineLog.error("fsync failed: \(error.code)")
            let code = error.code
            state.withLock { state in
                state.isDurabilityLost = true
                if state.ending == nil || state.ending == .finished { state.ending = .pausing(pauseReason(code, state)) }
            }
            return wake()
        }
        do {
            try environment.resumeStore.save(copy)
        } catch {
            // The older sidecar stays valid; it only claims less.
            engineLog.error("saving the resume sidecar failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        state.withLock { state in
            state.durable = copy
            state.savedAtWritten = written
        }
    }

    /// Makes the file exactly as long as what was received: an earlier try may have written more.
    private func finishFile() {
        let (part, total) = state.withLock { ($0.ending == .finished ? $0.part : nil, $0.map.total) }
        guard let part, let total, part.size != total else { return }
        do throws(PartFile.Failure) { try part.setSize(total) } catch {
            let code = error.code
            state.withLock { $0.ending = .pausing(pauseReason(code, $0)) }
        }
    }

    // MARK: - Progress

    private static func status(_ state: JobState, _ index: Int, _ now: Duration) -> SourceStatus {
        let source = state.sources[index]
        return SourceStatus(index: index, host: source.url.displayHost, role: source.role, state: source.state(now), bytes: source.bytes,
                            bytesPerSecond: source.meter.bytesPerSecond, connections: state.openConnections(source: index))
    }

    private static func progress(_ state: JobState, jobID: Job.ID, now: Duration) -> JobProgress {
        let speed = state.aggregateSpeed
        let received = state.map.received
        var eta: Duration?
        if state.isRunning, let total = state.map.total, speed > 1, now - state.startedAt >= .seconds(3) {
            eta = .seconds(min(Double(total - received) / speed, 1e12))
        }
        let isBackingOff = state.connections.values.contains { $0.phase == .backingOff }
        let segments = state.map.entries.map { entry in
            let isActive = entry.owner != nil
            // What a waiting connection gave back stays marked until somebody takes it.
            let isWaiting = !isActive && isBackingOff
            return SegmentSnapshot(start: entry.segment.start, end: entry.segment.end, cursor: entry.segment.cursor,
                                   state: entry.segment.isComplete ? .complete : isActive ? .active : isWaiting ? .backingOff : .unassigned,
                                   sourceIndex: entry.segment.sourceIndex)
        }
        return JobProgress(jobID: jobID, received: received, total: state.map.total, bytesPerSecond: speed, eta: eta,
                           connectionsActive: state.connections.values.count { $0.phase == .fetching },
                           connectionsTarget: state.wanted(now),
                           resumable: state.isRanged, segments: segments,
                           sources: state.sources.indices.map { status(state, $0, now) }, limiterActive: state.limiterActive)
    }
}

extension ResumeState {
    /// What is known about `sources` before any of them has been asked.
    fileprivate func runtimes(for requested: [Source]) -> [SourceRuntime] {
        requested.enumerated().map { index, source in
            var runtime = SourceRuntime(index: index, role: index == 0 ? .primary : .mirror, original: source.url)
            let known = sources.first { $0.originalURL == source.url }
            runtime.final = known?.finalURL
            runtime.validators = Validators(etag: known?.etag, lastModified: known?.lastModified)
            if index == 0, runtime.validators.ifRange == nil { runtime.validators = Validators(etag: etag, lastModified: lastModified) }
            if index > 0, known?.isDead == true { runtime.phase = .dead(reason: "dropped earlier") }
            return runtime
        }
    }
}
