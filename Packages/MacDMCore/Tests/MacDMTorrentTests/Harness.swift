import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

/// One torrent client with its own data and download folders, able to reach only this Mac.
final class TestClient: Sendable {
    let folder: TemporaryDirectory
    let client: TorrentClient
    private let box: SettingsBox

    init(folder: TemporaryDirectory? = nil, clock: any Clock<Duration> = ContinuousClock(),
         _ configure: (inout Settings) -> Void = { _ in }, environment adjust: (inout TorrentEnvironment) -> Void = { _ in }) throws {
        let folder = try folder ?? TemporaryDirectory()
        self.folder = folder
        try FileManager.default.createDirectory(at: folder.paths.defaultDownloadDirectory, withIntermediateDirectories: true)
        var value = Settings(paths: folder.paths)
        value.torrentPort = 0
        // Tests of the DHT turn it on.
        value.torrentDHTEnabled = false
        // So do tests of uTP; the others count TCP connections.
        value.torrentUTPEnabled = false
        configure(&value)
        let box = SettingsBox(value)
        self.box = box
        var environment = TorrentEnvironment(
            paths: folder.paths, settings: { box.value.withLock { $0 } }, network: .loopback(allowsHost: { LoopbackGuard.allows(host: $0) }),
            clock: clock, configureSession: { LoopbackGuard.install(in: $0) })
        adjust(&environment)
        client = TorrentClient(environment: environment)
    }

    private final class SettingsBox: Sendable {
        let value: Mutex<Settings>
        init(_ value: Settings) { self.value = Mutex(value) }
    }

    func changeSettings(_ change: (inout Settings) -> Void) async {
        box.value.withLock { change(&$0) }
        await client.settingsDidChange()
    }

    var downloads: URL { folder.paths.defaultDownloadDirectory }

    /// A job as the queue would make it.
    func job(_ fixture: TorrentFixture, seedPolicy: SeedPolicy? = .stopWhenComplete, _ change: (inout Job) -> Void = { _ in }) async throws -> Job {
        let preview = try await client.inspect(.file(fixture.metainfo))
        var state = preview.state
        state.seedPolicy = seedPolicy
        var job = Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
                      destinationDirectory: downloads.path(percentEncoded: false), totalBytes: preview.totalBytes, status: .running, torrent: state)
        change(&job)
        return job
    }

    /// Puts the finished files in place and returns the completed job for them.
    func seedJob(_ fixture: TorrentFixture, policy: SeedPolicy = .forever) async throws -> Job {
        let path = try fixture.write(to: downloads)
        return try await job(fixture, seedPolicy: policy) {
            $0.status = .completed
            $0.finalPath = path.path(percentEncoded: false)
        }
    }

    /// Starts seeding and waits until it is on the network.
    @discardableResult
    func seed(_ fixture: TorrentFixture, policy: SeedPolicy = .forever) async throws -> (job: Job, events: EventLog) {
        let job = try await seedJob(fixture, policy: policy)
        let log = EventLog(client.start(job, resume: true))
        await eventually { await self.client.torrentSnapshot(job.id)?.phase == .seeding }
        return (job, log)
    }
}

/// Collects the events of one stream.
final class EventLog: Sendable {
    private struct State {
        var events: [JobEvent] = []
        var isOver = false
    }
    private let state = Mutex(State())

    init(_ stream: AsyncStream<JobEvent>) {
        Task {
            for await event in stream { state.withLock { $0.events.append(event) } }
            state.withLock { $0.isOver = true }
        }
    }

    var events: [JobEvent] { state.withLock { $0.events } }
    var isOver: Bool { state.withLock { $0.isOver } }
    var progress: [JobProgress] { events.compactMap { if case .progress(let value) = $0 { value } else { nil } } }
    var lastState: TorrentState? { events.compactMap { if case .metadata(let value) = $0 { value } else { nil } }.last }
    var finished: FinishedDownload? { events.compactMap { if case .finished(let value) = $0 { value } else { nil } }.last }
    var failure: EngineError? { events.compactMap { if case .failed(let error, _) = $0 { error } else { nil } }.last }
    var paused: ResumeState? { events.compactMap { if case .paused(let value) = $0 { value } else { nil } }.last }

    /// Waits for the end and returns the finished download, or records what happened instead.
    @discardableResult
    func finish(within limit: Duration = .seconds(180), sourceLocation: SourceLocation = #_sourceLocation) async -> FinishedDownload? {
        await eventually(within: limit, sourceLocation: sourceLocation) { self.isOver }
        if finished == nil { Issue.record("Not finished: \(String(describing: events.last))", sourceLocation: sourceLocation) }
        return finished
    }
}

/// Real sockets need real time; polls instead of sleeping for a fixed time. The limit only ends a test
/// that hangs: on a busy Mac a client may take most of a minute to start.
@discardableResult
func eventually(within limit: Duration = .seconds(180), sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Condition never became true", sourceLocation: sourceLocation)
    return false
}

let mebibyte: Int64 = 1 << 20

extension TorrentFixture {
    /// Every wanted file under `root` matches its generated content.
    func matches(_ root: URL, skipping: Set<Int> = []) -> Bool {
        files.enumerated().allSatisfy { index, file in
            if file.isPadding || skipping.contains(index) { return true }
            let url = isSingleFile ? root : file.path.reduce(root) { $0.appending(path: $1) }
            return TorrentFixture.sha256(of: url) == file.content.sha256
        }
    }
}

/// Answers without a network, and remembers what it was asked.
final class FakeTracker: TrackerAnnouncing {
    struct Call: Sendable { var request: AnnounceRequest; var address: String; var at: Duration }
    private let calls = Mutex<[Call]>([])
    private let answer: @Sendable (AnnounceRequest, String) async throws -> AnnounceResponse
    private let clock: ManualClock?

    init(clock: ManualClock? = nil, _ answer: @escaping @Sendable (AnnounceRequest, String) async throws -> AnnounceResponse) {
        self.clock = clock
        self.answer = answer
    }

    var all: [Call] { calls.withLock { $0 } }

    func announce(_ request: AnnounceRequest, to address: String) async throws -> AnnounceResponse {
        calls.withLock { $0.append(Call(request: request, address: address, at: clock?.now.offset ?? .zero)) }
        return try await answer(request, address)
    }

    /// Always gives out these ports on this Mac.
    static func peers(_ ports: @escaping @Sendable () -> [UInt16]) -> FakeTracker {
        FakeTracker { _, _ in
            AnnounceResponse(interval: 1800, peers: ports().compactMap { PeerAddress(host: "127.0.0.1", port: $0) })
        }
    }
}

extension TorrentSession {
    /// Returns in the first turn of the session's queue after the step that entered `wanted`: true
    /// when it is still there. False when the session ended first. `watching` is called once
    /// nothing can be missed any more.
    ///
    /// Not a loop with `Task.yield()`: that leaves the queue for the shared threads, and on a busy
    /// Mac the session was through a short phase before the loop looked again, which then never ended.
    func reaches(_ wanted: Phase, watching: @Sendable () -> Void = {}) async -> Bool {
        #if DEBUG
        if phase != wanted, phase != .stopping {
            await withCheckedContinuation { continuation in
                phaseWaiters.append((wanted, continuation))
                watching()
            }
        } else {
            watching()
        }
        #else
        // A release build, as the benches use, has no waiters: it looks again and again.
        watching()
        while phase != wanted, phase != .stopping { await Task.yield() }
        #endif
        return phase == wanted
    }

    /// Runs on the session's own queue, so that a fast check cannot end before the pause.
    func pauseDuringCheck() async {
        async let check: Void = recheck()
        if await reaches(.checking) { await end(.pause) }
        await check
    }

    var peerPorts: [UInt16] { peers.values.map(\.stream.remote.port) }
    var readyPorts: [UInt16] { peers.values.filter(\.isReady).map(\.stream.remote.port) }

    /// The upload side of the only peer.
    var firstUpload: (isUnchoked: Bool, waiting: Int, inFlight: Int)? {
        peers.values.first.map { (!$0.amChoking, $0.uploads.count, $0.uploading) }
    }
}
