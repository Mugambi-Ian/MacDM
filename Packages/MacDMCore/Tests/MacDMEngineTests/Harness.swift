import CryptoKit
import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

extension Tag {
    /// Runs in real time for more than a couple of seconds.
    @Tag static var slow: Self
}

/// Compares every sidecar with the part file at the moment it is saved: a cursor must never be ahead
/// of the bytes, whatever happens next.
final class CheckingResumeStore: ResumeStoring {
    private let inner = MemoryResumeStore()
    private let content: RangeContent?
    private let failures = Mutex<[String]>([])
    private let count = Mutex(0)

    init(content: RangeContent? = nil) { self.content = content }

    var problems: [String] { failures.withLock { $0 } }
    var saves: Int { count.withLock { $0 } }

    func load(_ id: Job.ID) throws -> ResumeState? { try inner.load(id) }
    func delete(_ id: Job.ID) { inner.delete(id) }
    func save(_ state: ResumeState) throws {
        do { try Segment.validate(state.segments, total: state.total) } catch { failures.withLock { $0.append("\(error)") } }
        if let content, let problem = PartCheck.problem(state, content) { failures.withLock { $0.append(problem) } }
        try inner.save(state)
        count.withLock { $0 += 1 }
    }
}

/// `RangeServer` with an initialiser.
final class TestServer: Sendable {
    private let inner: RangeServer

    init() async throws { inner = try await RangeServer.start() }
    deinit { stop() }

    var baseURL: URL { inner.baseURL }
    var staticDirectory: URL { inner.staticDirectory }
    func url(_ name: String, size: Int64, seed: Int = 1, _ options: [String: String] = [:]) -> URL { inner.url(name, size: size, seed: seed, options) }
    func staticURL(_ path: String, _ options: [String: String] = [:]) -> URL { inner.staticURL(path, options) }
    func requests() throws -> [RangeServer.Request] { try inner.requests() }

    func stop() { inner.stop() }
}

enum PartCheck {
    /// Every byte below a cursor is right. With `untouched`, every byte above one is still a hole.
    static func problem(_ state: ResumeState, _ content: RangeContent, untouched: Bool = false) -> String? {
        guard let file = FileHandle(forReadingAtPath: state.partPath) else { return "no part file" }
        defer { try? file.close() }
        for segment in state.segments {
            var position = segment.start
            while position < segment.cursor {
                let end = min(segment.cursor, position + 1_048_576)
                try? file.seek(toOffset: UInt64(position))
                guard (try? file.read(upToCount: Int(end - position))) == content.data(position..<end) else {
                    return "wrong bytes in \(position)..<\(end)"
                }
                position = end
            }
            guard untouched, segment.end <= content.size else { continue }
            while position < segment.end {
                let end = min(segment.end, position + 1_048_576)
                try? file.seek(toOffset: UInt64(position))
                guard let data = try? file.read(upToCount: Int(end - position)), data.allSatisfy({ $0 == 0 }) else {
                    return "bytes written beyond the cursor in \(position)..<\(end)"
                }
                position = end
            }
        }
        return nil
    }
}

struct Outcome {
    var events: [JobEvent] = []

    var probed: ProbeResult? { events.lazy.compactMap { if case .probed(let probe) = $0 { probe } else { nil } }.first }
    var progress: [JobProgress] { events.compactMap { if case .progress(let progress) = $0 { progress } else { nil } } }
    var warnings: [EngineWarning] { events.compactMap { if case .warning(let warning) = $0 { warning } else { nil } } }
    var finished: FinishedDownload? { if case .finished(let file) = events.last { file } else { nil } }
    var paused: ResumeState? { if case .paused(let state) = events.last { state } else { nil } }
    var failure: EngineError? { if case .failed(let error, _) = events.last { error } else { nil } }
    var failedState: ResumeState? { if case .failed(_, let state) = events.last { state } else { nil } }
    var peakConnections: Int { progress.map(\.connectionsActive).max() ?? 0 }
}

/// An engine with everything it needs, in a directory of its own.
final class Harness: Sendable {
    let directory: TemporaryDirectory
    let store: CheckingResumeStore
    let secrets = MemorySecretStore()
    let profiles = MemoryHostProfileStore()
    let engine: DownloadEngine
    private let guardLog = LoopbackGuard.Log()

    init(content: RangeContent? = nil, settings: EngineSettings = EngineSettings(), clock: any Clock<Duration> = ContinuousClock(),
         sessionFactory: SessionFactory? = nil, freeSpace: (@Sendable (String) -> Int64?)? = nil, perHost: Int? = nil) throws {
        directory = try TemporaryDirectory()
        store = CheckingResumeStore(content: content)
        let guarded = SessionFactory { [guardLog] configuration, delegate, queue in
            LoopbackGuard.install(in: configuration, log: guardLog)
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        }
        var environment = EngineEnvironment(resumeStore: store, secrets: secrets, hostProfiles: profiles, settings: { settings }, clock: clock,
                                            sessionFactory: sessionFactory ?? guarded)
        if let freeSpace { environment.freeSpace = freeSpace }
        if let perHost { environment.hostBudget = HostBudget(perHost: perHost) }
        environment.jitter = { 1 }
        engine = DownloadEngine(environment: environment)
    }

    var path: String { directory.url.path(percentEncoded: false) }

    func request(_ urls: URL..., id: UUID = UUID(), policy: ConnectionPolicy = .default) -> JobRequest {
        JobRequest(jobID: id, sources: urls.enumerated().map { Source(url: $1, role: $0 == 0 ? .primary : .mirror) },
                   destinationDirectory: path, connectionPolicy: policy)
    }

    /// Runs to the end of the stream. `onEvent` may call the engine.
    func run(_ request: JobRequest, resume: ResumeState? = nil, onEvent: (JobEvent) async -> Void = { _ in }) async -> Outcome {
        var outcome = Outcome()
        for await event in await engine.start(request, resume: resume) {
            outcome.events.append(event)
            await onEvent(event)
        }
        return outcome
    }

    /// Runs until `fraction` has arrived, then pauses.
    func run(_ request: JobRequest, resume: ResumeState? = nil, pausingAt fraction: Double) async -> Outcome {
        var isPausing = false
        return await run(request, resume: resume) { event in
            guard case .progress(let progress) = event, !isPausing, progress.fraction ?? 0 >= fraction else { return }
            isPausing = true
            Task { await self.engine.pause(request.jobID) }
        }
    }

    /// Pauses as soon as something has arrived, at a speed that leaves minutes to do it.
    func runSlowlyAndPause(_ request: JobRequest) async -> ResumeState? {
        var slow = request
        slow.speedLimit = 32 * 1024
        var isPausing = false
        let state = await run(slow) { event in
            guard case .progress(let progress) = event, !isPausing, progress.received > 0 else { return }
            isPausing = true
            Task { await self.engine.pause(request.jobID) }
        }.paused
        return state.flatMap { $0.receivedBytes > 0 ? $0 : nil }
    }

    func expectNoProblems(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(store.problems == [], sourceLocation: sourceLocation)
        // The guard's own test in MacDMModelsTests trips it on purpose, in the same process.
        #expect(guardLog.violations == [], sourceLocation: sourceLocation)
    }
}

/// A clock on which every sleep is over at once and time moves only by sleeping.
final class SkippingClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let time = Mutex(Instant(offset: .zero))
    var now: Instant { time.withLock { $0 } }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        time.withLock { $0 = max($0, deadline) }
    }
}

func sha256(_ path: String) throws -> String {
    let file = try FileHandle(forReadingFrom: URL(filePath: path))
    defer { try? file.close() }
    var hasher = SHA256()
    while let data = try autoreleasepool(invoking: { try file.read(upToCount: 4 * 1_048_576) }), !data.isEmpty { hasher.update(data: data) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// The server's word for it, used for big files; small ones are checked with `RangeContent`.
func serverHash(_ server: TestServer, size: Int64, seed: Int) async throws -> String {
    let url = server.baseURL.appending(path: "hash/x").appending(queryItems: [.init(name: "size", value: "\(size)"), .init(name: "seed", value: "\(seed)")])
    return String(decoding: try await URLSession.shared.data(from: url).0, as: UTF8.self)
}

extension [RangeServer.Request] {
    /// Without probes.
    var fetches: [RangeServer.Request] { filter { $0.range != "bytes=0-0" } }
}

let MiB: Int64 = 1_048_576
