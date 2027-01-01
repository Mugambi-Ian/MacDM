import Foundation
import MacDMModels
@testable import MacDMQueue
import MacDMTestSupport
import Synchronization
import Testing

/// An engine that does only what the test tells it to.
actor FakeEngine: Downloading {
    private(set) var started: [JobRequest] = []
    private(set) var resumeStates: [Job.ID: ResumeState?] = [:]
    private(set) var paused: [Job.ID] = []
    private(set) var cancelled: [(id: Job.ID, deletePartFile: Bool)] = []
    private(set) var replaced: [(old: URL, new: URL)] = []
    private(set) var limits: [(global: Int64?, perJob: [Job.ID: Int64])] = []
    private(set) var policies: [Job.ID: ConnectionPolicy] = [:]
    private(set) var probed: [JobRequest] = []
    private var streams: [Job.ID: AsyncStream<JobEvent>.Continuation] = [:]
    private var probeResult: ProbeResult?
    private var replaceError: EngineError?
    private var holdStarts = false
    private var partPath = "/nowhere/file.macdmpart"
    private var resumeStore: (any ResumeStoring)?
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var startsHeld = 0

    var startedIDs: [Job.ID] { started.map(\.jobID) }
    var active: Set<Job.ID> { Set(streams.keys) }

    func start(_ request: JobRequest, resume: ResumeState?) async -> AsyncStream<JobEvent> {
        if holdStarts {
            startsHeld += 1
            await withCheckedContinuation { held.append($0) }
        }
        let (stream, continuation) = AsyncStream<JobEvent>.makeStream()
        started.append(request)
        resumeStates[request.jobID] = resume
        streams[request.jobID] = continuation
        return stream
    }

    /// Where the next paused download says its partial file is, and where that is recorded, as the
    /// real engine does when it stops.
    func setPart(_ path: String, store: any ResumeStoring) {
        partPath = path
        resumeStore = store
    }

    func pause(_ id: Job.ID) async {
        paused.append(id)
        let state = ResumeState(jobID: id, partPath: partPath, total: 100,
                                segments: [Segment(start: 0, end: 100, cursor: 40)])
        try? resumeStore?.save(state)
        end(id, with: .paused(state))
    }

    func cancel(_ id: Job.ID, deletePartFile: Bool) async {
        cancelled.append((id, deletePartFile))
        streams.removeValue(forKey: id)?.finish()
    }

    func replaceSource(_ id: Job.ID, old: URL, new: URL) async throws {
        if let replaceError { throw replaceError }
        replaced.append((old, new))
    }

    func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async { limits.append((global, perJob)) }
    func setConnectionPolicy(_ id: Job.ID, _ policy: ConnectionPolicy) async { policies[id] = policy }
    func snapshot(_ id: Job.ID) async -> JobProgress? { nil }

    func probe(_ request: JobRequest) async throws -> ProbeResult {
        probed.append(request)
        guard let probeResult else { throw EngineError.invalidURL }
        return probeResult
    }

    private(set) var checkpoints = 0
    private(set) var stallResets = 0
    func checkpointAll() async { checkpoints += 1 }
    func resetStallTimers() async { stallResets += 1 }

    // MARK: Script

    func send(_ event: JobEvent, to id: Job.ID) {
        streams[id]?.yield(event)
    }

    func end(_ id: Job.ID, with event: JobEvent) {
        streams[id]?.yield(event)
        streams.removeValue(forKey: id)?.finish()
    }

    func endSilently(_ id: Job.ID) { streams.removeValue(forKey: id)?.finish() }

    func finish(_ id: Job.ID, bytes: Int64 = 100) {
        end(id, with: .finished(FinishedDownload(jobID: id, partPath: "/nowhere/file.macdmpart", bytes: bytes)))
    }

    func setProbeResult(_ result: ProbeResult) { probeResult = result }
    func setReplaceError(_ error: EngineError) { replaceError = error }
    func holdNextStarts() { holdStarts = true }
    func releaseStarts() {
        holdStarts = false
        for continuation in held { continuation.resume() }
        held = []
    }
}

final class FakeMedia: MediaDownloading {
    struct State {
        var started: [(job: Job, selection: MediaSelection)] = []
        var paused: [Job.ID] = []
        var cancelled: [Job.ID] = []
        var streams: [Job.ID: AsyncStream<JobEvent>.Continuation] = [:]
        var checkpoints = 0
    }
    let state = Mutex(State())

    func checkpoint() async { state.withLock { $0.checkpoints += 1 } }

    func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest {
        throw EngineError.manifestInvalid("not scripted")
    }

    func start(_ job: Job, selection: MediaSelection, resume: MediaResumeState?) -> AsyncStream<JobEvent> {
        let (stream, continuation) = AsyncStream<JobEvent>.makeStream()
        state.withLock {
            $0.started.append((job, selection))
            $0.streams[job.id] = continuation
        }
        return stream
    }

    func pause(_ id: Job.ID) async {
        state.withLock {
            $0.paused.append(id)
            $0.streams.removeValue(forKey: id)?.finish()
        }
    }

    func cancel(_ id: Job.ID, deleteWorkingFiles: Bool) async {
        state.withLock {
            $0.cancelled.append(id)
            $0.streams.removeValue(forKey: id)?.finish()
        }
    }

    func send(_ event: JobEvent, to id: Job.ID) {
        state.withLock { _ = $0.streams[id]?.yield(event) }
    }

    func end(_ id: Job.ID) {
        state.withLock { $0.streams.removeValue(forKey: id)?.finish() }
    }
}

/// Succeeds at once unless `manual` is set.
final class FakePost: PostProcessing {
    struct State {
        var manual = false
        var ran: [(job: Job, partPath: String)] = []
        var cancelled: [Job.ID] = []
        var streams: [Job.ID: AsyncStream<PostEvent>.Continuation] = [:]
    }
    let state = Mutex(State())

    func run(_ job: Job, partPath: String) -> AsyncStream<PostEvent> {
        let (stream, continuation) = AsyncStream<PostEvent>.makeStream()
        state.withLock {
            $0.ran.append((job, partPath))
            if $0.manual {
                $0.streams[job.id] = continuation
            } else {
                var done = job
                done.finalPath = job.destinationDirectory + "/" + job.name
                continuation.yield(.done(done))
                continuation.finish()
            }
        }
        return stream
    }

    func cancel(_ id: Job.ID) async {
        state.withLock {
            $0.cancelled.append(id)
            $0.streams[id]?.yield(.failed(JobError(code: "cancelled", message: "Cancelled.")))
            $0.streams.removeValue(forKey: id)?.finish()
        }
    }

    func send(_ event: PostEvent, to id: Job.ID, last: Bool = false) {
        state.withLock {
            $0.streams[id]?.yield(event)
            if last { $0.streams.removeValue(forKey: id)?.finish() }
        }
    }
}

/// A queue with everything around it faked.
struct Harness {
    let engine = FakeEngine()
    let media = FakeMedia()
    let post = FakePost()
    let jobs: MemoryJobStore
    let resume = MemoryResumeStore()
    let secrets = MemorySecretStore()
    let settings: MemorySettingsStore
    let clock = ManualClock()
    let queue: QueueController

    init(jobs saved: [Job] = [], jobStore: MemoryJobStore? = nil, streamingVideo: Bool = Features.streamingVideo,
         _ configure: (inout Settings) -> Void = { _ in }) {
        var value = Settings()
        value.downloadDirectory = "/nowhere/downloads"
        configure(&value)
        settings = MemorySettingsStore(value)
        jobs = jobStore ?? MemoryJobStore(saved)
        queue = QueueController(engine: engine, media: media, post: post, jobs: jobs, resume: resume,
                                secrets: secrets, settings: settings, system: UnrestrictedConditions(), clock: clock,
                                environment: QueueEnvironment(streamingVideo: streamingVideo))
    }

    static func started(jobs: [Job] = [], streamingVideo: Bool = Features.streamingVideo,
                        _ configure: (inout Settings) -> Void = { _ in }) async throws -> Harness {
        let harness = Harness(jobs: jobs, streamingVideo: streamingVideo, configure)
        try await harness.queue.start()
        return harness
    }

    func add(_ count: Int) async -> [Job.ID] {
        await queue.add((1...count).map { draft("file\($0).bin") })
    }

    func job(_ id: Job.ID) async -> Job? { await queue.allJobs().first { $0.id == id } }
    func status(_ id: Job.ID) async -> JobStatus? { await job(id)?.status }

    func jobs(in status: JobStatus) async -> [Job.ID] {
        await queue.allJobs().filter { $0.status == status }.map(\.id)
    }

    /// Waits for the engine to have been asked to start exactly these, in any order.
    func expectActive(_ ids: [Job.ID], sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) { await engine.active == Set(ids) }
    }
}

func link(_ name: String) -> URL { URL(string: "http://127.0.0.1:9/f/\(name)")! }

func draft(_ name: String) -> JobDraft { JobDraft(url: link(name), origin: .manual) }

/// Lets the queue's tasks run until `condition` holds. No sleeping; gives up after two minutes, which only a busy Mac needs.
func eventually(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(120))
    while ContinuousClock.now < deadline {
        if await condition() { return }
        await Task.yield()
    }
    Issue.record("Condition never became true", sourceLocation: sourceLocation)
}

/// Gives any stray work a chance to happen before asserting that it did not.
func settleTasks() async {
    for _ in 0..<500 { await Task.yield() }
}
