import Foundation
import MacDMEngine
import MacDMModels
import Synchronization

/// HLS and DASH downloads (spec/08).
///
/// Contract with the queue: the events are those of the engine, plus `.merging`. `.paused` and
/// `.failed` carry counts only; the pieces are listed in `media/<jobID>/state.json`. A finished file
/// is called `<name>.macdmpart.mp4` or `.mkv`: the extension is the container it really has.
public actor MediaDownloader: MediaDownloading {
    private let environment: MediaEnvironment
    /// Not actor state, so that a pause right after `start` always finds the job.
    private let runs = Mutex<[Job.ID: MediaRun]>([:])

    public init(environment: MediaEnvironment) { self.environment = environment }

    /// Throws `EngineError.drmProtected`, `.liveStreamUnsupported`, or `.ffmpegMissing` for what cannot
    /// be saved; the message of the error is meant for the owner.
    public func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest {
        guard url.isWebURL else { throw EngineError.invalidURL }
        let settings = environment.settings()
        let request = JobRequest(sources: [Source(url: url)], destinationDirectory: "", request: context, inlineSecrets: secrets)
        let loader = ManifestLoader(session: await environment.engine.makeFetchSession(request), retriesNetworkErrors: false)
        let document = try await loader.load(url)
        let manifest = try await ManifestFormats.format(of: document).inspect(document, settings: settings, loader: loader)
        guard await MediaTools.ffmpeg(environment.tools, settings: settings) != nil else { throw EngineError.ffmpegMissing }
        return manifest
    }

    /// Starts or continues. The stream ends after `.finished`, `.failed`, or `.paused`; a cancelled
    /// job's stream just ends. A selection without video and audio stands for the defaults.
    public nonisolated func start(_ job: Job, selection: MediaSelection, resume: MediaResumeState?) -> AsyncStream<JobEvent> {
        let (stream, events) = AsyncStream<JobEvent>.makeStream()
        let run = MediaRun(job: job, selection: selection, resume: resume, environment: environment, events: events)
        let isNew = runs.withLock { runs in
            guard runs[job.id] == nil else { return false }
            runs[job.id] = run
            return true
        }
        guard isNew else {
            events.yield(.failed(.jobAlreadyRunning, nil))
            events.finish()
            return stream
        }
        Task { await run.start { [weak self] in self?.runs.withLock { $0[job.id] = nil } } }
        return stream
    }

    /// Returns once the finished pieces are recorded and nothing is running any more.
    public func pause(_ id: Job.ID) async { await run(id)?.stop(.paused) }

    /// Also works for a job that is not running: then only its files are deleted, if asked.
    public func cancel(_ id: Job.ID, deleteWorkingFiles: Bool) async {
        if let run = run(id) { await run.stop(.cancelled(deleteWorkingFiles: deleteWorkingFiles)) }
        // Also when the job finished before the cancel reached it.
        if deleteWorkingFiles { MediaRun.deleteFiles(WorkingDirectory(paths: environment.paths, job: id)) }
    }

    /// Records the finished pieces of every running job at once: used before sleep.
    public func checkpoint() async {
        for run in runs.withLock({ Array($0.values) }) { await run.recordProgress() }
    }

    private func run(_ id: Job.ID) -> MediaRun? { runs.withLock { $0[id] } }
}

public struct MediaEnvironment: Sendable {
    public var paths: AppPaths
    /// Shares its connections, global speed limit, and error rules; there is no second HTTP stack.
    public var engine: DownloadEngine
    public var secrets: any SecretStoring
    public var settings: @Sendable () -> Settings
    public var tools: any ToolLocating
    public var clock: any Clock<Duration>

    public init(paths: AppPaths, engine: DownloadEngine, secrets: any SecretStoring,
                settings: @escaping @Sendable () -> Settings, tools: any ToolLocating, clock: any Clock<Duration> = ContinuousClock()) {
        self.paths = paths
        self.engine = engine
        self.secrets = secrets
        self.settings = settings
        self.tools = tools
        self.clock = clock
    }
}
