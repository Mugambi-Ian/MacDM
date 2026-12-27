import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMPost

private final class PowerSystem: SystemActions {
    private let log = Mutex<[String]>([])
    let failure: JobError?
    var calls: [String] { log.withLock { $0 } }
    init(failure: JobError? = nil) { self.failure = failure }
    func note(_ call: String) { log.withLock { $0.append(call) } }
    private func act(_ call: String) throws {
        note(call)
        if let failure { throw failure }
    }
    func open(_ file: URL) async {}
    func reveal(_ files: [URL]) async {}
    func moveToTrash(_ item: URL) async throws {}
    func downloadFinished(_ file: URL) async {}
    func sleep() async throws { try act("sleep") }
    func shutDown() async throws { try act("shutDown") }
    func quit() async { try? act("quit") }
}

private final class Recorded: Sendable {
    private let events = Mutex<[AfterAllController.Event]>([])
    var all: [AfterAllController.Event] { events.withLock { $0 } }
    func add(_ event: AfterAllController.Event) { events.withLock { $0.append(event) } }
}

private struct Countdown {
    let clock = ManualClock()
    let system: PowerSystem
    let settings: MemorySettingsStore
    let controller: AfterAllController
    let events = Recorded()
    var job = Job(name: "a", sources: [], destinationDirectory: "/nowhere", status: .queued)

    init(_ action: AfterAll, failure: JobError? = nil) async {
        var value = Settings()
        value.afterAllDownloads = action
        settings = MemorySettingsStore(value)
        system = PowerSystem(failure: failure)
        controller = AfterAllController(settings: settings, system: system, clock: clock)
        let stream = await controller.events()
        let events = events
        Task { for await event in stream { events.add(event) } }
    }

    func send(_ status: JobStatus, _ other: Job? = nil) async {
        var job = other ?? job
        job.status = status
        await controller.handle(.jobChanged(job))
    }

    /// The one download runs and completes.
    func finishAll() async {
        await send(.queued)
        await send(.running)
        await send(.processing)
        await send(.completed)
    }

    /// Lets the countdown reach its next sleep, then moves time a second at a time.
    func tick(_ seconds: Int) async {
        for _ in 0..<seconds {
            await wait { clock.sleeperCount > 0 }
            await clock.advance(by: .seconds(1))
        }
    }

    func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Condition never became true", sourceLocation: sourceLocation)
    }

    var afterAll: AfterAll {
        get async { await settings.settings.afterAllDownloads }
    }

    func quiet() async {
        for _ in 0..<200 { await Task.yield() }
        await clock.advance(by: .seconds(120))
        try? await Task.sleep(for: .milliseconds(50))
    }
}

@Suite struct AfterAllTests {
    @Test(arguments: [(AfterAll.sleep, 60, "sleep"), (.shutDown, 60, "shutDown"), (.quit, 10, "quit")])
    func P14_countsDownThenActsOnceAndResets(_ action: AfterAll, seconds: Int, call: String) async {
        let run = await Countdown(action)
        await run.controller.beforeActing { [system = run.system] in system.note("flush") }
        await run.finishAll()
        await run.tick(seconds - 1)
        await run.wait { run.events.all.count == seconds }
        #expect(run.system.calls.isEmpty)
        #expect(run.events.all.first == .countdown(action, secondsLeft: seconds))
        #expect(run.events.all.last == .countdown(action, secondsLeft: 1))
        await run.tick(1)
        await run.wait { run.system.calls.count == 2 }
        #expect(run.system.calls == ["flush", call])
        #expect(run.events.all.last == .fired(action))
        #expect(await run.afterAll == AfterAll.none)
        // A later small download does nothing.
        var next = run.job
        next.id = UUID()
        for status in [JobStatus.queued, .running, .completed] { await run.send(status, next) }
        await run.quiet()
        #expect(run.system.calls.count == 2)
    }

    @Test func P14_cancelAborts() async {
        let run = await Countdown(.sleep)
        await run.finishAll()
        await run.tick(3)
        await run.controller.cancel()
        await run.wait { run.events.all.last == .cancelled }
        await run.quiet()
        #expect(run.system.calls.isEmpty)
        #expect(await run.afterAll == .sleep)
    }

    @Test(arguments: [JobStatus.queued, .paused, .running])
    func P15_addingADownloadAborts(_ status: JobStatus) async {
        let run = await Countdown(.shutDown)
        await run.finishAll()
        await run.tick(5)
        await run.send(status, Job(name: "new", sources: [], destinationDirectory: "/nowhere"))
        await run.wait { run.events.all.last == .cancelled }
        await run.quiet()
        #expect(run.system.calls.isEmpty)
    }

    @Test func startingAnOldDownloadAgainAborts() async {
        let run = await Countdown(.sleep)
        await run.finishAll()
        await run.tick(1)
        await run.send(.queued)
        await run.wait { run.events.all.last == .cancelled }
        await run.quiet()
        #expect(run.system.calls.isEmpty)
    }

    @Test func somethingAddedWhileNotificationsAreFlushedStillAborts() async {
        let run = await Countdown(.sleep)
        await run.controller.beforeActing { [controller = run.controller] in
            await controller.handle(.jobChanged(Job(name: "late", sources: [], destinationDirectory: "/nowhere")))
        }
        await run.finishAll()
        await run.tick(60)
        await run.wait { run.events.all.last == .cancelled }
        #expect(run.system.calls.isEmpty)
    }

    @Test func switchingItOffDuringTheCountdownStopsIt() async throws {
        let run = await Countdown(.shutDown)
        await run.finishAll()
        await run.tick(30)
        try await run.settings.update { $0.afterAllDownloads = .none }
        await run.tick(30)
        await run.wait { run.events.all.last == .cancelled }
        #expect(run.system.calls.isEmpty)
    }

    @Test func nothingWithoutACompletedDownloadOrAnEnd() async {
        let run = await Countdown(.sleep)
        // Only failures, then a pause as the last move, then what was already completed at launch.
        for status in [JobStatus.queued, .running, .failed] { await run.send(status) }
        var other = run.job
        other.id = UUID()
        await run.send(.completed, other)
        await run.send(.queued, run.job)
        await run.send(.paused)
        await run.quiet()
        #expect(run.events.all.isEmpty)
        #expect(run.system.calls.isEmpty)
    }

    @Test func waitsForEveryJobAndCountsOneEndingInFailure() async {
        let run = await Countdown(.quit)
        var other = run.job
        other.id = UUID()
        await run.send(.queued)
        await run.send(.queued, other)
        await run.send(.completed)
        await run.quiet()
        #expect(run.events.all.isEmpty)
        await run.send(.failed, other)
        await run.wait { !run.events.all.isEmpty }
    }

    @Test func theQueueFinishedHandlerRunsWithTheSettingOff() async {
        let run = await Countdown(.none)
        let finished = Recorded()
        await run.controller.onQueueFinished { finished.add(.cancelled) }
        await run.finishAll()
        await run.wait { finished.all.count == 1 }
        await run.quiet()
        #expect(run.events.all.isEmpty)
    }

    @Test(arguments: [("automationDenied", AfterAllController.Event.denied), ("shutDownFailed", .failed(.shutDown))])
    func aRefusalIsReported(_ code: String, event: AfterAllController.Event) async {
        let run = await Countdown(.shutDown, failure: JobError(code: code, message: "no"))
        await run.finishAll()
        await run.tick(60)
        await run.wait { run.events.all.last == event }
    }
}
