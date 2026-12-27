import Foundation
import MacDMModels
import Synchronization

/// A unique directory, deleted with this object. Every path a test touches belongs under one.
public final class TemporaryDirectory: Sendable {
    public let url: URL

    public init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "macdm-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// App paths entirely inside this directory.
    public var paths: AppPaths {
        AppPaths(dataDirectory: url.appending(path: "data", directoryHint: .isDirectory),
                 hyperDMDirectory: url.appending(path: "hyperdm", directoryHint: .isDirectory),
                 defaultDownloadDirectory: url.appending(path: "downloads", directoryHint: .isDirectory))
    }
}

/// A clock that moves only when told to (spec/12 section 5.2 rule 3).
public final class ManualClock: Clock, Sendable {
    public struct Instant: InstantProtocol {
        public var offset: Duration
        public func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        public func duration(to other: Instant) -> Duration { other.offset - offset }
        public static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UUID: Sleeper] = [:]
        /// Cancelled before their continuation was stored.
        var cancelled: Set<UUID> = []
    }

    private let state = Mutex(State())

    public init() {}

    public var now: Instant { state.withLock { $0.now } }
    public var minimumResolution: Duration { .zero }
    /// Tasks currently asleep. Wait for the expected number before advancing.
    public var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    public func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        defer { state.withLock { _ = $0.cancelled.remove(id) } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = state.withLock { state in
                    if state.cancelled.contains(id) { return .failure(CancellationError()) }
                    if deadline <= state.now { return .success(()) }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let sleeper = state.withLock { state in
                state.cancelled.insert(id)
                return state.sleepers.removeValue(forKey: id)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward and wakes sleepers in deadline order, each seeing its own deadline as now.
    /// Yields between them so that a woken task may go back to sleep within the same advance.
    public func advance(by duration: Duration) async {
        let target = now.advanced(by: duration)
        while true {
            await Self.settle()
            let next: Sleeper? = state.withLock { state in
                guard let (id, sleeper) = state.sleepers.min(by: { $0.value.deadline < $1.value.deadline }),
                      sleeper.deadline <= target else {
                    state.now = max(state.now, target)
                    return nil
                }
                state.now = max(state.now, sleeper.deadline)
                state.sleepers[id] = nil
                return sleeper
            }
            guard let next else { break }
            next.continuation.resume()
        }
        await Self.settle()
    }

    private static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// Fails any request to a host other than this Mac (spec/12 section 5.2 rule 1). Add it to a session
/// with `LoopbackGuard.install(in:log:)`; the log lists what was stopped in that session only, so that
/// one test cannot fail another.
public class LoopbackGuard: URLProtocol {
    /// Hosts stopped in the sessions that were given this log.
    public final class Log: Sendable {
        private let recorded = Mutex<[String]>([])
        /// The system makes the protocol objects itself and tells them nothing about their session, so
        /// each log has a protocol class of its own.
        fileprivate let className = "MacDMLoopbackGuard_" + UUID().uuidString.replacing("-", with: "")

        public init() {
            guard let made = objc_allocateClassPair(LoopbackGuard.self, className, 0) else {
                preconditionFailure("no class for a loopback guard")
            }
            objc_registerClassPair(made)
            LoopbackGuard.logs.withLock { $0[className] = self }
        }

        public var violations: [String] { recorded.withLock { $0 } }
        fileprivate func record(_ host: String) { recorded.withLock { $0.append(host) } }
    }

    private static let refused = Mutex<[String]>([])
    /// Hosts refused by `allows(host:)`, in the whole test process. Sessions have a `Log` instead.
    public static var violations: [String] { refused.withLock { $0 } }

    fileprivate static let logs = Mutex<[String: Log]>([:])

    /// `log` may be shared by several sessions.
    @discardableResult
    public static func install(in configuration: URLSessionConfiguration, log: Log = Log()) -> Log {
        if let guardClass = NSClassFromString(log.className) {
            configuration.protocolClasses = [guardClass] + (configuration.protocolClasses ?? [])
        }
        return log
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host() else { return false }
        return !isLoopback(host)
    }

    private static func isLoopback(_ host: String) -> Bool {
        ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost")
    }

    /// For connections that do not go through `URLSession`: raw TCP and UDP. A host other than this
    /// Mac is recorded as a violation and must not be contacted.
    public static func allows(host: String) -> Bool {
        if isLoopback(host) { return true }
        refused.withLock { $0.append(host) }
        return false
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        let name = String(cString: object_getClassName(self))
        Self.logs.withLock { $0[name] }?.record(request.url?.host() ?? "?")
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override public func stopLoading() {}
}

// MARK: - In-memory stores

public actor MemoryJobStore: JobStoring {
    public private(set) var jobs: [Job]
    public init(_ jobs: [Job] = []) { self.jobs = jobs }
    public func loadAll() async throws -> [Job] { jobs }
    public func upsert(_ job: Job) async {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job } else { jobs.append(job) }
    }
    public func remove(_ id: Job.ID) async { jobs.removeAll { $0.id == id } }
    public func flush() async throws {}
}

public final class MemoryResumeStore: ResumeStoring {
    private let states = Mutex<[Job.ID: ResumeState]>([:])
    public init() {}
    public func load(_ id: Job.ID) throws -> ResumeState? { states.withLock { $0[id] } }
    public func save(_ state: ResumeState) throws { states.withLock { $0[state.jobID] = state } }
    public func delete(_ id: Job.ID) { states.withLock { $0[id] = nil } }
}

public actor MemorySettingsStore: SettingsStoring {
    public private(set) var settings: Settings
    public init(_ settings: Settings = Settings()) { self.settings = settings }
    public func load() async throws -> Settings { settings }
    @discardableResult
    public func update(_ change: @Sendable (inout Settings) -> Void) async throws -> Settings {
        change(&settings)
        return settings
    }
}

public actor MemoryHostProfileStore: HostProfileStoring {
    public private(set) var profiles: [String: HostProfile] = [:]
    public init() {}
    public func profile(forHost host: String) async -> HostProfile? { profiles[host] }
    public func save(_ profile: HostProfile) async { profiles[profile.host] = profile }
    public func reset() async { profiles = [:] }
}

public final class MemorySecretStore: SecretStoring {
    private let values = Mutex<[SecretKey: String]>([:])
    public init() {}
    public func get(_ key: SecretKey) throws -> String? { values.withLock { $0[key] } }
    public func set(_ value: String?, for key: SecretKey) throws { values.withLock { $0[key] = value } }
    public func removeAll(forJob id: Job.ID) throws {
        values.withLock { values in
            for key in SecretKey.all(forJob: id) { values[key] = nil }
        }
    }
}
