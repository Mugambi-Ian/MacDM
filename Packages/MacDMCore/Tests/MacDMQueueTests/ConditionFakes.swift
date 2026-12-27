import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

@testable import MacDMQueue

/// System conditions that change only when the test says so.
final class FakeConditions: SystemConditions {
    private struct State {
        var network = NetworkState()
        var networks: [AsyncStream<NetworkState>.Continuation] = []
        var events: [AsyncStream<SystemEvent>.Continuation] = []
        var unmounted: Set<String> = []
        var free: Int64? = 1_000_000_000_000
    }

    private let state = Mutex(State())

    init(network: NetworkState = NetworkState()) {
        state.withLock { $0.network = network }
    }

    func networkUpdates() -> AsyncStream<NetworkState> {
        let (stream, continuation) = AsyncStream<NetworkState>.makeStream()
        state.withLock {
            continuation.yield($0.network)
            $0.networks.append(continuation)
        }
        return stream
    }

    func systemEvents() -> AsyncStream<SystemEvent> {
        let (stream, continuation) = AsyncStream<SystemEvent>.makeStream()
        state.withLock { $0.events.append(continuation) }
        return stream
    }

    func volumeAvailable(_ path: String) -> Bool { state.withLock { !$0.unmounted.contains(path) } }
    func freeSpace(_ path: String) -> Int64? { state.withLock { $0.unmounted.contains(path) ? nil : $0.free } }

    func setNetwork(_ network: NetworkState) {
        state.withLock { state in
            state.network = network
            for continuation in state.networks { continuation.yield(network) }
        }
    }

    func send(_ event: SystemEvent) {
        state.withLock { state in
            for continuation in state.events { continuation.yield(event) }
        }
    }

    func setUnmounted(_ paths: Set<String>) { state.withLock { $0.unmounted = paths } }
    func setFree(_ bytes: Int64?) { state.withLock { $0.free = bytes } }
}

final class FakeSleep: SleepPreventing {
    private let state = Mutex<(held: Bool, changes: [Bool])>((false, []))

    var held: Bool { state.withLock { $0.held } }
    var changes: [Bool] { state.withLock { $0.changes } }

    func setSleepPrevented(_ prevented: Bool) {
        state.withLock { state in
            guard state.held != prevented else { return }
            state.held = prevented
            state.changes.append(prevented)
        }
    }
}

/// Wall-clock time that follows the manual clock, in a time zone of the test's choosing.
final class TestTime: Sendable {
    let clock: ManualClock
    private let start: Date
    private let state: Mutex<(jump: TimeInterval, zone: TimeZone)>

    init(clock: ManualClock, start: Date, zone: TimeZone) {
        self.clock = clock
        self.start = start
        state = Mutex((0, zone))
    }

    var now: Date {
        let elapsed = clock.now.offset.components
        return start.addingTimeInterval(TimeInterval(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            + state.withLock { $0.jump })
    }

    var calendar: Calendar { gregorian(state.withLock { $0.zone }) }

    func jump(by seconds: TimeInterval) { state.withLock { $0.jump += seconds } }
    func setZone(_ zone: TimeZone) { state.withLock { $0.zone = zone } }
}

let utc = TimeZone(identifier: "UTC")!
let newYork = TimeZone(identifier: "America/New_York")!

func gregorian(_ zone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar
}

/// A date from an ISO 8601 string such as `2027-01-01T22:59:00Z`.
func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

func time(_ hour: Int, _ minute: Int = 0) -> TimeOfDay { TimeOfDay(hour: hour, minute: minute)! }

/// A queue with a scripted machine around it.
struct Rig {
    static let folder = "/nowhere/downloads"

    let engine = FakeEngine()
    let media = FakeMedia()
    let post = FakePost()
    let clock = ManualClock()
    let conditions: FakeConditions
    let sleep = FakeSleep()
    let trash = FakeTrash()
    let resume = MemoryResumeStore()
    let torrents = FakeTorrents()
    let torrentFiles = FakeTorrentFiles()
    let jobs: MemoryJobStore
    let settings: MemorySettingsStore
    let time: TestTime
    let queue: QueueController

    init(at start: String = "2027-01-04T12:00:00Z", zone: TimeZone = utc, network: NetworkState = NetworkState(),
         jobs saved: [Job] = [], places: [Job.ID: String] = [:], _ configure: (inout Settings) -> Void = { _ in }) async throws {
        var value = Settings()
        value.downloadDirectory = Self.folder
        configure(&value)
        settings = MemorySettingsStore(value)
        conditions = FakeConditions(network: network)
        let time = TestTime(clock: clock, start: date(start), zone: zone)
        self.time = time
        jobs = MemoryJobStore(saved)
        queue = QueueController(
            engine: engine, media: media, post: post, jobs: jobs, resume: resume,
            secrets: MemorySecretStore(), settings: settings, system: conditions, clock: clock,
            environment: QueueEnvironment(now: { time.now }, calendar: { time.calendar }, sleep: sleep, trash: { [trash] in try trash.take($0) }),
            torrents: torrents, torrentFiles: torrentFiles)
        torrents.state.withLock { $0.places = places }
        try await queue.start()
    }

    func add(_ count: Int = 1) async -> [Job.ID] {
        await queue.add((1...count).map { draft("file\($0).bin") })
    }

    func status(_ id: Job.ID) async -> JobStatus? { await queue.allJobs().first { $0.id == id }?.status }
    func reason(_ id: Job.ID) async -> WaitReason? { await queue.activities[id]?.waitReason }
    func nextChange() async -> ScheduleChange? { await queue.makeSummary().nextScheduleChange }

    func expectStatus(_ id: Job.ID, _ status: JobStatus, sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) { await self.status(id) == status }
    }

    func expectActive(_ ids: [Job.ID], sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) { await engine.active == Set(ids) }
    }

    func expectWaiting(_ id: Job.ID, _ reason: WaitReason, sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) {
            let waiting = await self.status(id) == .waiting
            let why = await self.reason(id)
            return waiting && why == reason
        }
    }

    /// Changes the path and waits for the queue to hear of it.
    func setNetwork(_ network: NetworkState, sourceLocation: SourceLocation = #_sourceLocation) async {
        conditions.setNetwork(network)
        await eventually(sourceLocation: sourceLocation) { await queue.rawNetwork == network }
    }

    func advance(_ seconds: Int) async {
        await clock.advance(by: .seconds(seconds))
        await settleTasks()
    }

    func edit(_ change: (inout Settings) -> Void) async {
        var value = await settings.settings
        change(&value)
        let edited = value
        _ = try? await settings.update { $0 = edited }
        await queue.settingsDidChange()
    }

    /// The engine pauses a job by itself.
    func enginePause(_ id: Job.ID, _ reason: PauseReason) async {
        await engine.send(.warning(.pausing(reason)), to: id)
        await engine.end(id, with: .paused(ResumeState(
            jobID: id, partPath: "/nowhere/file.macdmpart", total: 500_000_000,
            segments: [Segment(start: 0, end: 500_000_000, cursor: 100_000_000)])))
    }
}

final class FakeTrash: Sendable {
    let items = Mutex<[String]>([])
    let isFull = Mutex(false)
    func take(_ url: URL) throws {
        guard !isFull.withLock({ $0 }) else { throw CocoaError(.fileWriteNoPermission) }
        items.withLock { $0.append(url.path(percentEncoded: false)) }
    }
}
