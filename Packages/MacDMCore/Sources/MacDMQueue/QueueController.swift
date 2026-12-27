import Foundation
import MacDMModels

/// Decides which jobs run (spec/04). The only caller of `Downloading.start` and the only writer of
/// `Job.status`.
public actor QueueController: DraftAccepting, JobInserting {
    public init(engine: any Downloading, media: any MediaDownloading, post: any PostProcessing,
                jobs: any JobStoring, resume: any ResumeStoring, secrets: any SecretStoring,
                settings: any SettingsStoring, system: any SystemConditions, clock: any Clock<Duration>) { fatalError("WP4") }

    /// Each call returns an independent stream. It begins with `.jobChanged` for every job already
    /// loaded, then a `.summary`.
    public func events() -> AsyncStream<QueueEvent> { fatalError("WP4") }

    // MARK: Lifecycle

    /// Loads jobs and settings, recovers interrupted jobs, and runs the scheduler once.
    public func start() async throws { fatalError("WP4") }
    /// Quit: checkpoints and stops running jobs, saves them as `queued`, and flushes the store.
    public func shutDown() async { fatalError("WP4") }
    /// Every job, in queue order.
    public func allJobs() async -> [Job] { fatalError("WP4") }

    // MARK: Commands (all idempotent)

    /// Ids of the jobs that were added. Use `submit` to learn about duplicates.
    @discardableResult
    public func add(_ drafts: [JobDraft]) async -> [Job.ID] { fatalError("WP4") }
    public func submit(_ drafts: [JobDraft]) async -> [AddOutcome] { fatalError("WP4") }
    public func insert(_ jobs: [Job]) async { fatalError("WP4") }
    /// Paused or failed to queued.
    public func resume(_ ids: [Job.ID]) async { fatalError("WP4") }
    public func pause(_ ids: [Job.ID]) async { fatalError("WP4") }
    /// Runs immediately, ignoring the slot limit and the schedule.
    public func startNow(_ ids: [Job.ID]) async { fatalError("WP4") }
    public func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async { fatalError("WP4") }
    /// Deletes the part file and sidecar and queues from zero.
    public func restart(_ ids: [Job.ID]) async { fatalError("WP4") }
    /// nil moves to the end.
    public func move(_ ids: [Job.ID], before: Job.ID?) async { fatalError("WP4") }
    public func setPriority(_ ids: [Job.ID], _ p: Int) async { fatalError("WP4") }
    public func update(_ id: Job.ID, _ change: JobEdit) async { fatalError("WP4") }
    public func updateLink(_ id: Job.ID, newURL: URL) async throws { fatalError("WP4") }
    /// "Keep Anyway" after `checksumMismatch`: finalises the kept part file without verifying it.
    public func keepAnyway(_ id: Job.ID) async { fatalError("WP21") }
    public func pauseAll() async { fatalError("WP4") }
    public func resumeAll() async { fatalError("WP4") }
    public func settingsDidChange() async { fatalError("WP4") }
}

/// Network path, volumes, and free space from the system. System notifications are passed in by the
/// app, which can import AppKit.
public final class LiveSystemConditions: SystemConditions {
    public init(systemEvents: AsyncStream<SystemEvent>) { fatalError("WP9") }
    public func networkUpdates() -> AsyncStream<NetworkState> { fatalError("WP9") }
    public func volumeAvailable(_ path: String) -> Bool { fatalError("WP9") }
    public func freeSpace(_ path: String) -> Int64? { fatalError("WP9") }
    public func systemEvents() -> AsyncStream<SystemEvent> { fatalError("WP9") }
}
