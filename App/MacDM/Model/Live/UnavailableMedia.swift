import Foundation
import MacDMModels

/// Stands in for `MediaDownloader` while `Features.streamingVideo` is off. The queue refuses streams
/// before they get here.
struct UnavailableMedia: MediaDownloading {
    private static let explanation = JobError.streamingUnavailable.message

    func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest {
        throw EngineError.manifestInvalid(Self.explanation)
    }

    func start(_ job: Job, selection: MediaSelection, resume: MediaResumeState?) -> AsyncStream<JobEvent> {
        AsyncStream { continuation in
            continuation.yield(.warning(.media(Self.explanation)))
            continuation.yield(.failed(.manifestInvalid(Self.explanation), nil))
            continuation.finish()
        }
    }

    func pause(_ id: Job.ID) async {}
    func cancel(_ id: Job.ID, deleteWorkingFiles: Bool) async {}
}
