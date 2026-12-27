import Foundation

// Seams between modules. Each protocol names the module that implements it.

// MARK: - Storage (MacDMStore)

public protocol JobStoring: Sendable {
    func loadAll() async throws -> [Job]
    func upsert(_ job: Job) async
    func remove(_ id: Job.ID) async
    func flush() async throws
}

public protocol ResumeStoring: Sendable {
    func load(_ id: Job.ID) throws -> ResumeState?
    /// Atomic and synchronous: called by the engine after `fsync` of the part file.
    func save(_ state: ResumeState) throws
    func delete(_ id: Job.ID)
}

public protocol SettingsStoring: Sendable {
    func load() async throws -> Settings
    /// The only way to save. `change` is applied to the stored settings in one step, so that writers
    /// cannot undo each other's changes: set only what is to change. Returns the result. Throws, and
    /// changes nothing, when the stored settings cannot be read.
    @discardableResult
    func update(_ change: @Sendable (inout Settings) -> Void) async throws -> Settings
}

public protocol HostProfileStoring: Sendable {
    func profile(forHost host: String) async -> HostProfile?
    func save(_ profile: HostProfile) async
    /// "Reset Host Profiles" in Advanced settings.
    func reset() async
}

// MARK: - Downloading

/// The engine as the queue sees it, so that queue tests can script one. Implemented by
/// `DownloadEngine` (MacDMEngine).
public protocol Downloading: Sendable {
    /// Starts or resumes. The stream ends after `.finished`, `.failed`, or `.paused`.
    func start(_ request: JobRequest, resume: ResumeState?) async -> AsyncStream<JobEvent>
    /// Graceful: flush, persist, stop.
    func pause(_ id: Job.ID) async
    func cancel(_ id: Job.ID, deletePartFile: Bool) async
    /// "Update Link" on a running job. For a job that is not running, the queue probes the new URL
    /// itself and compares it with the sidecar.
    func replaceSource(_ id: Job.ID, old: URL, new: URL) async throws
    /// Bytes per second; nil means none. Jobs missing from `perJob` have no limit of their own.
    func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async
    func setConnectionPolicy(_ id: Job.ID, _ policy: ConnectionPolicy) async
    func snapshot(_ id: Job.ID) async -> JobProgress?
    /// Probes the primary source without downloading: used by the Add sheet and Update Link.
    func probe(_ request: JobRequest) async throws -> ProbeResult
    /// Persists every running job without stopping it: used before sleep.
    func checkpointAll() async
    /// Restarts stall timers after wake, so that time asleep does not count.
    func resetStallTimers() async
}

/// Implemented by `MediaDownloader` (MacDMMedia).
public protocol MediaDownloading: Sendable {
    func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest
    /// With `resume` nil the implementation looks for saved state in the job's working directory itself.
    func start(_ job: Job, selection: MediaSelection, resume: MediaResumeState?) -> AsyncStream<JobEvent>
    func pause(_ id: Job.ID) async
    func cancel(_ id: Job.ID, deleteWorkingFiles: Bool) async
    /// Persists every running job without stopping it: used before sleep.
    func checkpoint() async
}

extension MediaDownloading {
    public func checkpoint() async {}
}

/// Implemented by `PostProcessor` (MacDMPost).
public protocol PostProcessing: Sendable {
    /// The stream ends after `.done` or `.failed`.
    func run(_ job: Job, partPath: String) -> AsyncStream<PostEvent>
    /// `wasInPlace`: see `FinishedDownload`.
    func run(_ job: Job, partPath: String, wasInPlace: Bool) -> AsyncStream<PostEvent>
    func cancel(_ id: Job.ID) async
}

extension PostProcessing {
    public func run(_ job: Job, partPath: String, wasInPlace: Bool) -> AsyncStream<PostEvent> { run(job, partPath: partPath) }
}

// MARK: - Entry points into the queue (MacDMQueue)

/// Accepts new downloads. Implemented by `QueueController`; used by feeds, capture, and the app.
public protocol DraftAccepting: Sendable {
    /// One outcome per draft, in order.
    func submit(_ drafts: [JobDraft]) async -> [AddOutcome]
}

/// Accepts fully formed jobs, keeping their ids and status: HyperDM import and undo of Remove.
/// Implemented by `QueueController`.
public protocol JobInserting: Sendable {
    /// Jobs whose id is already in the list are ignored.
    func insert(_ jobs: [Job]) async
}

// MARK: - Browser capture

public struct CaptureStatus: Sendable, Equatable {
    public var running: Int
    public var queued: Int
    public var bytesPerSecond: Double

    public init(running: Int, queued: Int, bytesPerSecond: Double) {
        self.running = running
        self.queued = queued
        self.bytesPerSecond = bytesPerSecond
    }
}

/// One row of the extension popup.
public struct CaptureJob: Codable, Sendable, Equatable {
    public var id: Job.ID
    public var name: String
    public var fraction: Double?
    public var bytesPerSecond: Double
    public var status: JobStatus

    public init(id: Job.ID, name: String, fraction: Double?, bytesPerSecond: Double, status: JobStatus) {
        self.id = id
        self.name = name
        self.fraction = fraction
        self.bytesPerSecond = bytesPerSecond
        self.status = status
    }
}

/// What the loopback API needs from the rest of the app. Implemented by an adapter in the app,
/// since the capture module sits below the queue.
public protocol CaptureHandling: DraftAccepting {
    /// `confirm: true`: show the Add sheet instead of adding.
    func confirm(_ drafts: [JobDraft]) async
    func captureStatus() async -> CaptureStatus
    func activeJobs(limit: Int) async -> [CaptureJob]
    /// False when there is no such job.
    func pauseJob(_ id: Job.ID) async -> Bool
    func resumeJob(_ id: Job.ID) async -> Bool
    func captureSettings() async -> Settings
    /// The browser gave up waiting for the answer to the request that made this job, and still has
    /// the download. Removes the job and returns true if it has received nothing yet; false if it
    /// stays. True also when the job is already gone.
    func withdraw(_ id: Job.ID) async -> Bool
}

extension CaptureHandling {
    public func withdraw(_ id: Job.ID) async -> Bool { false }
}
