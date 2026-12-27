import Foundation
import MacDMModels

/// The queue as the app sees it: the public interface of `QueueController`, plus `probe` and
/// `inspect`, which the Add sheet needs and which the adapter forwards to the engine and the media
/// downloader.
protocol QueueFacade: Sendable {
    /// Each call returns an independent stream that begins with every loaded job and a summary.
    func events() async -> AsyncStream<QueueEvent>
    func start() async throws
    /// What `start` found that the owner should know. Each is returned once.
    func takeLaunchNotices() async -> [LaunchNotice]
    func shutDown() async
    func allJobs() async -> [Job]

    @discardableResult func add(_ drafts: [JobDraft]) async -> [Job.ID]
    func submit(_ drafts: [JobDraft]) async -> [AddOutcome]
    func insert(_ jobs: [Job]) async
    func resume(_ ids: [Job.ID]) async
    func pause(_ ids: [Job.ID]) async
    func startNow(_ ids: [Job.ID]) async
    func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async
    func restart(_ ids: [Job.ID]) async
    func move(_ ids: [Job.ID], before: Job.ID?) async
    func setPriority(_ ids: [Job.ID], _ p: Int) async
    func update(_ id: Job.ID, _ change: JobEdit) async
    func updateLink(_ id: Job.ID, newURL: URL) async throws
    func pauseAll() async
    func resumeAll() async
    func settingsDidChange() async

    func probe(_ request: JobRequest) async throws -> ProbeResult
    /// What a video stream offers. Throws `EngineError`, for a protected or live stream too.
    func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest
    /// A browser takes a download back: false when it stays because it has begun.
    func withdraw(_ id: Job.ID) async -> Bool
}

extension QueueFacade {
    func takeLaunchNotices() async -> [LaunchNotice] { [] }
    func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest {
        throw EngineError.manifestInvalid("Video streams need the real queue.")
    }
    func withdraw(_ id: Job.ID) async -> Bool { false }
}
