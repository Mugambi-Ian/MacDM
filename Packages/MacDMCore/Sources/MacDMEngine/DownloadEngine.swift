import Foundation
import MacDMModels

/// Downloads jobs over HTTP(S) with many connections (spec/01).
///
/// Contract with post-processing: before `.finished` is sent, the resume sidecar is saved one last
/// time, for ranged and unranged downloads alike. Post-processing reads the final URL and
/// `Last-Modified` from it and then deletes it.
public actor DownloadEngine: Downloading {
    private let environment: EngineEnvironment
    private let clock: EngineClock
    private let globalLimit: TokenBucket
    private var limits: [Job.ID: Int64]?
    private var runners: [Job.ID: JobRunner] = [:]

    public init(environment: EngineEnvironment) {
        self.environment = environment
        clock = EngineClock(environment.clock)
        globalLimit = TokenBucket(rate: nil, now: clock.elapsed)
    }

    /// Starts or resumes a job. Events end with `.finished`, `.failed`, or `.paused`; a cancelled
    /// job's stream just ends.
    ///
    /// With `resume` nil, progress saved for this job in the resume store is used. To start from the
    /// beginning, delete the sidecar first.
    public func start(_ request: JobRequest, resume: ResumeState?) -> AsyncStream<JobEvent> {
        let (stream, events) = AsyncStream<JobEvent>.makeStream()
        let id = request.jobID
        guard runners[id] == nil else {
            events.yield(.failed(.jobAlreadyRunning, nil))
            events.finish()
            return stream
        }
        let runner = JobRunner(request: request, resume: resume, environment: environment, clock: clock, globalLimit: globalLimit,
                               speedLimit: limits?[id] ?? request.speedLimit, events: events)
        runners[id] = runner
        runner.start { [weak self] in await self?.ended(id) }
        return stream
    }

    private func ended(_ id: Job.ID) { runners[id] = nil }

    /// Returns once everything received is on the disk and the sidecar is saved.
    public func pause(_ id: Job.ID) async { await runners[id]?.stop(.paused) }

    /// Also works for a job that is not running: then only its files are deleted, if asked.
    public func cancel(_ id: Job.ID, deletePartFile: Bool) async {
        if let runner = runners[id] { await runner.stop(.cancelled(deletePartFile: deletePartFile)) }
        // A runner that was already pausing or finishing has kept its files.
        guard deletePartFile, runners[id] == nil else { return }
        if let saved = try? environment.resumeStore.load(id) { PartFile.delete(saved.partPath) }
        environment.resumeStore.delete(id)
    }

    public func replaceSource(_ id: Job.ID, old: URL, new: URL) async throws {
        guard let runner = runners[id] else { throw EngineError.jobNotFound }
        try await runner.replaceSource(old: old, new: new)
    }

    public func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async {
        globalLimit.setRate(global)
        limits = perJob
        for (id, runner) in runners { runner.setSpeedLimit(perJob[id]) }
    }

    public func setConnectionPolicy(_ id: Job.ID, _ policy: ConnectionPolicy) async { runners[id]?.setPolicy(policy) }

    public func snapshot(_ id: Job.ID) async -> JobProgress? { runners[id]?.progress() }

    public func probe(_ request: JobRequest) async throws -> ProbeResult {
        let setup = RequestSetup(request, environment: environment, settings: environment.settings())
        guard let source = setup.sources.first, source.url.isWebURL else { throw EngineError.invalidURL }
        return try await Prober(requests: setup.requests, sessions: setup.sessions, clock: clock, jitter: environment.jitter,
                                retriesNetworkErrors: false).probe(source.url, index: 0)
    }

    public func checkpointAll() async {
        await withTaskGroup { group in
            for runner in runners.values { group.addTask { await runner.checkpoint() } }
        }
    }

    public func resetStallTimers() async {
        for runner in runners.values { runner.resetStallTimer() }
    }

    /// For fetches outside a job of the engine's own: same cookies, credentials, proxy, and limits.
    /// `request.sources[0]` is the origin that the job's secrets belong to.
    package func makeFetchSession(_ request: JobRequest) -> FetchSession {
        FetchSession(request: request, environment: environment, clock: clock, globalLimit: globalLimit,
                     speedLimit: limits?[request.jobID] ?? request.speedLimit) { [weak self] in
            guard let limits = await self?.limits else { return request.speedLimit }
            return limits[request.jobID]
        }
    }
}

/// Splits a request into clean URLs and the rules for asking them.
struct RequestSetup {
    var sources: [Source]
    var requests: RequestFactory
    var sessions: SessionMaker

    init(_ request: JobRequest, environment: EngineEnvironment, settings: EngineSettings) {
        var credentials: [RequestFactory.Credential] = []
        sources = request.sources.map { source in
            var source = source
            let (url, authorization) = source.url.separatingUserInfo()
            source.url = url
            if let authorization { credentials.append(.init(origin: url, authorization: authorization)) }
            return source
        }
        var secrets = request.inlineSecrets ?? JobSecrets()
        if request.inlineSecrets == nil, request.request.hasCookie || request.request.hasAuthorization {
            do { secrets = try environment.secrets.jobSecrets(request.jobID) } catch {
                // The server will say what it thinks of a request without them.
                engineLog.error("the job's secrets cannot be read")
            }
        }
        let origin = sources.first?.url ?? URL(filePath: "/")
        if let authorization = secrets.authorization { credentials.insert(.init(origin: origin, authorization: authorization), at: 0) }
        sessions = SessionMaker(factory: environment.sessionFactory, settings: settings,
                                proxyPassword: settings.proxy.isEmpty ? nil : try? environment.secrets.get(.proxyPassword))
        requests = RequestFactory(jar: CookieJar(seed: secrets.cookie, origin: origin), credentials: credentials, context: request.request,
                                  userAgent: settings.userAgent, proxyLogin: sessions.proxyLogin(),
                                  refusesNearerAddresses: request.refusesNearerAddresses, origins: sources.map(\.url))
    }
}

public struct EngineEnvironment: Sendable {
    public var resumeStore: any ResumeStoring
    public var secrets: any SecretStoring
    public var hostProfiles: any HostProfileStoring
    public var settings: @Sendable () -> EngineSettings
    public var clock: any Clock<Duration>
    public var sessionFactory: SessionFactory
    /// Free bytes for a folder; nil when unknown. Tests replace it.
    var freeSpace: @Sendable (String) -> Int64? = Volume.freeSpace
    /// One for all downloads of an engine: they share what each host is asked for.
    var hostBudget = HostBudget()
    /// Factor for back-off delays, plus or minus 20 percent.
    var jitter: @Sendable () -> Double = { .random(in: 0.8...1.2) }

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
