import Foundation
import MacDMModels

/// Downloads jobs over HTTP(S) with many connections (spec/01).
///
/// Contract with post-processing: before `.finished` is sent, the resume sidecar is saved one last
/// time, for ranged and unranged downloads alike. Post-processing reads the final URL and
/// `Last-Modified` from it and then deletes it.
public actor DownloadEngine: Downloading {
    public init(environment: EngineEnvironment) { fatalError("WP1") }

    /// Starts or resumes a job. Events end with `.finished`, `.failed`, or `.paused`.
    public func start(_ request: JobRequest, resume: ResumeState?) -> AsyncStream<JobEvent> { fatalError("WP1") }
    public func pause(_ id: Job.ID) async { fatalError("WP1") }
    public func cancel(_ id: Job.ID, deletePartFile: Bool) async { fatalError("WP1") }
    public func replaceSource(_ id: Job.ID, old: URL, new: URL) async throws { fatalError("WP1") }
    public func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async { fatalError("WP1") }
    public func setConnectionPolicy(_ id: Job.ID, _ policy: ConnectionPolicy) async { fatalError("WP1") }
    public func snapshot(_ id: Job.ID) async -> JobProgress? { fatalError("WP1") }
    public func probe(_ request: JobRequest) async throws -> ProbeResult { fatalError("WP1") }
    public func checkpointAll() async { fatalError("WP1") }
    public func resetStallTimers() async { fatalError("WP1") }
}

public struct EngineEnvironment: Sendable {
    public var resumeStore: any ResumeStoring
    public var secrets: any SecretStoring
    public var hostProfiles: any HostProfileStoring
    public var settings: @Sendable () -> EngineSettings
    public var clock: any Clock<Duration>
    public var sessionFactory: SessionFactory

    public init(resumeStore: any ResumeStoring, secrets: any SecretStoring, hostProfiles: any HostProfileStoring,
                settings: @escaping @Sendable () -> EngineSettings, clock: any Clock<Duration> = ContinuousClock(),
                sessionFactory: SessionFactory = .live) {
        self.resumeStore = resumeStore
        self.secrets = secrets
        self.hostProfiles = hostProfiles
        self.settings = settings
        self.clock = clock
        self.sessionFactory = sessionFactory
    }
}

/// Creates one `URLSession` per connection. Tests adjust the configuration, for example to add the
/// loopback guard's protocol class.
public struct SessionFactory: Sendable {
    public var makeSession: @Sendable (URLSessionConfiguration, any URLSessionDelegate, OperationQueue) -> URLSession

    public init(makeSession: @escaping @Sendable (URLSessionConfiguration, any URLSessionDelegate, OperationQueue) -> URLSession) {
        self.makeSession = makeSession
    }

    public static let live = SessionFactory { configuration, delegate, queue in
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }
}
