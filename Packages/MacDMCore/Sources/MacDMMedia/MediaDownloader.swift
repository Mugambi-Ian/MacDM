import Foundation
import MacDMEngine
import MacDMModels

/// HLS and DASH downloads (spec/08).
public actor MediaDownloader: MediaDownloading {
    public init(environment: MediaEnvironment) { fatalError("WP18") }

    public func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest { fatalError("WP18") }
    public nonisolated func start(_ job: Job, selection: MediaSelection, resume: MediaResumeState?) -> AsyncStream<JobEvent> { fatalError("WP18") }
    public func pause(_ id: Job.ID) async { fatalError("WP18") }
    public func cancel(_ id: Job.ID, deleteWorkingFiles: Bool) async { fatalError("WP18") }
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

/// Default track choices (spec/08 sections 3.3 and 4.2). Pure.
public enum MediaDefaults {
    public static func selection(for manifest: MediaManifest, settings: Settings, locale: Locale = .current) -> MediaSelection { fatalError("WP18") }
}
