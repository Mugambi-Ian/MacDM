import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMQueue

private let offline = NetworkState(satisfied: false)

// MARK: Schedule

@Test func Q6_jobsWaitForTheWindowAndStartAtItsBoundary() async throws {
    let h = try await Rig(at: "2027-01-04T22:59:00Z") {
        $0.scheduleWindows = [ScheduleWindow(start: time(23), end: time(7))]
    }
    let ids = await h.add(2)
    for id in ids { await h.expectWaiting(id, .schedule) }
    #expect(await h.nextChange() == ScheduleChange(date: date("2027-01-04T23:00:00Z"), resumes: true))

    await h.advance(59)
    #expect(await h.status(ids[0]) == .waiting)
    #expect(await h.engine.startedIDs.isEmpty)

    await h.advance(1)
    await h.expectActive(ids)
    #expect(await h.status(ids[0]) == .running)
    #expect(await h.nextChange() == ScheduleChange(date: date("2027-01-05T07:00:00Z"), resumes: false))
}

@Test func Q7_aFridayWindowRunsIntoSaturday() async throws {
    // 2027-01-01 is a Friday.
    let h = try await Rig(at: "2027-01-02T02:00:00Z") {
        $0.scheduleWindows = [ScheduleWindow(days: [.friday], start: time(23), end: time(7))]
    }
    let id = await h.add()[0]
    await h.expectActive([id])

    await h.advance(5 * 3600)
    await h.expectWaiting(id, .schedule)
    await eventually { await h.engine.paused == [id] }
    await h.advance(3600)
    #expect(await h.status(id) == .waiting)
    #expect(await h.nextChange() == ScheduleChange(date: date("2027-01-08T23:00:00Z"), resumes: true))
}

@Test func Q8_aClockJumpIsEvaluatedAtOnce() async throws {
    let h = try await Rig(at: "2027-01-04T22:00:00Z") {
        $0.scheduleWindows = [ScheduleWindow(start: time(23), end: time(7))]
    }
    let id = await h.add()[0]
    await h.expectWaiting(id, .schedule)

    h.time.jump(by: 2 * 3600)
    h.conditions.send(.clockChanged)
    await h.expectActive([id])

    // And back again, out of the window.
    h.time.jump(by: -2 * 3600)
    h.conditions.send(.clockChanged)
    await h.expectWaiting(id, .schedule)
}

@Test func Q9_aStartSkippedBySpringForwardFiresOnceAtThree() async throws {
    // New York, 2027-03-14: 02:00 EST becomes 03:00 EDT, so 01:59 EST is 06:59 UTC.
    let h = try await Rig(at: "2027-03-14T06:59:00Z", zone: newYork) {
        $0.scheduleWindows = [ScheduleWindow(start: time(2, 30), end: time(5))]
    }
    let id = await h.add()[0]
    await h.expectWaiting(id, .schedule)
    let three = date("2027-03-14T07:00:00Z")
    #expect(await h.nextChange() == ScheduleChange(date: three, resumes: true))
    #expect(gregorian(newYork).component(.hour, from: three) == 3)

    await h.advance(59)
    #expect(await h.engine.startedIDs.isEmpty)
    await h.advance(1)
    await h.expectActive([id])

    await h.advance(3600)
    #expect(await h.engine.startedIDs == [id])
    #expect(await h.engine.paused.isEmpty)
    // 05:00 EDT.
    #expect(await h.nextChange() == ScheduleChange(date: date("2027-03-14T09:00:00Z"), resumes: false))
}

@Test func Q9_aRepeatedHourCountsOnce() {
    // New York, 2027-11-07: 01:00 to 02:00 happens twice; 01:30 EDT is 05:30 UTC.
    let window = [ScheduleWindow(start: time(1, 30), end: time(1, 45))]
    func table(_ text: String) -> Timetable {
        Timetable(schedule: window, bandwidth: [], at: date(text), calendar: gregorian(newYork))
    }
    #expect(table("2027-11-07T05:30:00Z").allowed)
    #expect(!table("2027-11-07T05:45:00Z").allowed)
    #expect(!table("2027-11-07T06:30:00Z").allowed)
    #expect(table("2027-11-07T06:30:00Z").nextChange == ScheduleChange(date: date("2027-11-08T06:30:00Z"), resumes: true))
}

@Test func aWindowInsideTheSkippedHourIsEmptyThatDay() {
    let table = Timetable(schedule: [ScheduleWindow(start: time(2, 15), end: time(2, 45))], bandwidth: [],
                          at: date("2027-03-14T05:00:00Z"), calendar: gregorian(newYork))
    #expect(!table.allowed)
    // The next day, 02:15 EDT.
    #expect(table.nextChange == ScheduleChange(date: date("2027-03-15T06:15:00Z"), resumes: true))
}

@Test func windowRules() {
    func table(_ windows: [ScheduleWindow], at text: String = "2027-01-04T12:00:00Z") -> Timetable {
        Timetable(schedule: windows, bandwidth: [], at: date(text), calendar: gregorian(utc))
    }
    let none = table([])
    #expect(none.allowed && none.nextChange == nil && none.nextBoundary == nil)
    #expect(table([ScheduleWindow(enabled: false, start: time(1), end: time(2))]).allowed)

    // Equal times last 24 hours, and every day of them never pauses.
    let always = table([ScheduleWindow(start: time(9), end: time(9))])
    #expect(always.allowed && always.nextChange == nil)
    // Monday 2027-01-04 09:00 to Tuesday 09:00.
    let monday = ScheduleWindow(days: [.monday], start: time(9), end: time(9))
    #expect(table([monday]).nextChange == ScheduleChange(date: date("2027-01-05T09:00:00Z"), resumes: false))
    #expect(!table([monday], at: "2027-01-05T09:00:00Z").allowed)

    // Touching windows are one stretch.
    let touching = table([ScheduleWindow(start: time(11), end: time(13)), ScheduleWindow(start: time(13), end: time(15))])
    #expect(touching.nextChange == ScheduleChange(date: date("2027-01-04T15:00:00Z"), resumes: false))
    #expect(touching.nextBoundary == date("2027-01-04T13:00:00Z"))

    // Enabled, but on no day: nothing is ever allowed.
    let never = table([ScheduleWindow(days: [], start: time(1), end: time(2))])
    #expect(!never.allowed && never.nextChange == nil)
}

@Test func startNowIgnoresTheSchedule() async throws {
    let h = try await Rig { $0.scheduleWindows = [ScheduleWindow(start: time(23), end: time(7))] }
    let ids = await h.add(2)
    await h.queue.startNow([ids[0]])
    await h.expectActive([ids[0]])
    await h.expectWaiting(ids[1], .schedule)

    await h.advance(11 * 3600)
    await h.expectActive(ids)
    await h.advance(8 * 3600)
    // The window has ended; only the job the owner started carries on.
    await h.expectActive([ids[0]])
    await h.expectWaiting(ids[1], .schedule)
}

@Test func aTimeZoneChangeAndNewSettingsAreEvaluatedAtOnce() async throws {
    let h = try await Rig { $0.scheduleWindows = [ScheduleWindow(start: time(6), end: time(8))] }
    let id = await h.add()[0]
    await h.expectWaiting(id, .schedule)
    // Noon UTC is 07:00 in New York.
    h.time.setZone(newYork)
    h.conditions.send(.timeZoneChanged)
    await h.expectActive([id])

    await h.edit { $0.scheduleWindows = [ScheduleWindow(start: time(20), end: time(21))] }
    await h.expectWaiting(id, .schedule)
    await h.edit { $0.scheduleWindows = [] }
    await h.expectActive([id])
    #expect(await h.nextChange() == nil)
}

// MARK: Bandwidth

@Test func Q10_theEngineGetsTheLimitInForceAtEachChange() async throws {
    let h = try await Rig(at: "2027-01-04T09:59:00Z") {
        $0.globalLimit = 100_000
        $0.bandwidthWindows = [
            BandwidthWindow(start: time(10), end: time(11), limit: 500_000),
            BandwidthWindow(start: time(10, 30), end: time(11), limit: 200_000),
            BandwidthWindow(enabled: false, start: time(9), end: time(12), limit: 1),
        ]
    }
    let id = await h.add()[0]
    await h.expectActive([id])
    #expect(await h.engine.limits.isEmpty)

    func expectGlobal(_ limit: Int64?, sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) { await h.engine.limits.last.map { $0.global == limit } ?? false }
        #expect(await h.queue.makeSummary().effectiveGlobalLimit == limit, sourceLocation: sourceLocation)
    }
    await h.advance(60)
    await expectGlobal(500_000)
    // The tortoise wins over the windows.
    await h.edit { $0.limitEnabled = true }
    await expectGlobal(100_000)
    await h.edit { $0.limitEnabled = false }
    await expectGlobal(500_000)
    await h.advance(30 * 60)
    await expectGlobal(200_000)
    await h.advance(30 * 60)
    await expectGlobal(nil)
    #expect(await h.engine.limits.map(\.global) == [500_000, 100_000, 500_000, 200_000, nil])
    // A bandwidth window says nothing about when downloads may run.
    #expect(await h.nextChange() == nil)
    #expect(await h.status(id) == .running)
}

@Test func perJobLimitsFallBackToTheDefault() async throws {
    let h = try await Rig { $0.defaultJobLimit = 50_000 }
    var limited = draft("a.bin")
    limited.speedLimit = 10_000
    let ids = await h.queue.add([limited, draft("b.bin")])
    await eventually { await h.engine.limits.last?.perJob == [ids[0]: 10_000, ids[1]: 50_000] }
    await h.queue.update(ids[0], .speedLimit(nil))
    await h.edit { $0.defaultJobLimit = 0 }
    await eventually { await h.engine.limits.last?.perJob == [:] }
}

// MARK: Network

@Test func Q11_aShortLossIsRiddenOutAndALongOneWaits() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])

    await h.setNetwork(offline)
    await h.advance(10)
    #expect(await h.status(id) == .running)
    await h.setNetwork(NetworkState())
    await h.advance(60)
    #expect(await h.status(id) == .running)
    #expect(await h.engine.paused.isEmpty)

    await h.setNetwork(offline)
    await h.advance(29)
    #expect(await h.status(id) == .running)
    await h.advance(11)
    await h.expectWaiting(id, .network)
    await eventually { await h.engine.paused == [id] }

    await h.setNetwork(NetworkState())
    await h.advance(1)
    #expect(await h.status(id) == .waiting)
    await h.advance(1)
    await h.expectActive([id])
    #expect(await h.status(id) == .running)
}

@Test func newJobsWaitAsSoonAsTheLossHasLastedTwoSeconds() async throws {
    let h = try await Rig()
    let first = await h.add()[0]
    await h.expectActive([first])
    await h.setNetwork(offline)
    await h.advance(2)
    await eventually { await h.queue.network == offline }
    let second = await h.queue.add([draft("late.bin")])[0]
    await h.expectWaiting(second, .network)
    #expect(await h.status(first) == .running)
    // Starting by hand does not conjure up a network.
    await h.queue.startNow([second])
    #expect(await h.status(second) == .waiting)
}

@Test func aLaunchWithoutNetworkWaits() async throws {
    let h = try await Rig(network: offline)
    let id = await h.add()[0]
    await h.expectWaiting(id, .network)
    #expect(await h.engine.startedIDs.isEmpty)
}

@Test func constrainedAndExpensivePathsFollowTheirSettings() async throws {
    let h = try await Rig()
    // Off unless the owner turns it on: a download is something the owner asked for.
    #expect(!Settings().pauseOnConstrainedNetwork)
    await h.edit { $0.pauseOnConstrainedNetwork = true }
    let ids = await h.add(2)
    await h.expectActive(ids)
    await h.queue.startNow([ids[0]])

    await h.setNetwork(NetworkState(constrained: true))
    await h.advance(2)
    await h.expectWaiting(ids[1], .constrainedNetwork)
    await h.expectActive([ids[0]])

    await h.edit { $0.pauseOnConstrainedNetwork = false }
    await h.expectActive(ids)

    // Expensive paths are allowed until the owner says otherwise.
    await h.setNetwork(NetworkState(expensive: true))
    await h.advance(2)
    #expect(await h.status(ids[1]) == .running)
    await h.edit { $0.pauseOnExpensiveNetwork = true }
    await h.expectWaiting(ids[1], .expensiveNetwork)
    await h.queue.startNow([ids[1]])
    await h.expectActive(ids)
}

@Test func anEnginePauseForTheNetworkIsRetried() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    await h.enginePause(id, .networkUnavailable)
    await h.expectWaiting(id, .network)

    // The path never looked lost, so it is tried again after 30 s.
    await h.advance(30)
    await h.expectActive([id])

    // With the path lost too, it waits for the path.
    await h.enginePause(id, .networkUnavailable)
    await h.expectWaiting(id, .network)
    await h.setNetwork(offline)
    await h.advance(120)
    #expect(await h.status(id) == .waiting)
    await h.setNetwork(NetworkState())
    await h.advance(2)
    await h.expectActive([id])
}

// MARK: Disk

@Test func Q12_aFullDiskWaitsAndResumesWhenSpaceIsFreed() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    h.conditions.setFree(50_000_000)
    await h.enginePause(id, .diskFull(needed: 400_000_000, available: 50_000_000))
    await h.expectWaiting(id, .disk)

    await h.advance(30)
    #expect(await h.status(id) == .waiting)
    // More, but short of the 400 MB left plus 100 MB.
    h.conditions.setFree(500_000_000)
    await h.advance(30)
    #expect(await h.status(id) == .waiting)

    h.conditions.setFree(500_000_001)
    await h.advance(30)
    await h.expectActive([id])
    #expect(await h.status(id) == .running)
    #expect(await h.engine.startedIDs == [id, id])
}

@Test func aFullDiskWithNothingFreedIsNotRetried() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    await h.enginePause(id, .diskFull(needed: 1, available: 0))
    await h.expectWaiting(id, .disk)
    await h.advance(300)
    #expect(await h.status(id) == .waiting)
    // The owner can still insist.
    await h.queue.resume([id])
    await h.expectActive([id])
}

@Test func anUnmountedVolumeWaitsForTheMount() async throws {
    let h = try await Rig()
    h.conditions.setUnmounted([Rig.folder])
    let id = await h.add()[0]
    await h.expectWaiting(id, .volumeUnavailable)
    await h.queue.startNow([id])
    #expect(await h.status(id) == .waiting)

    h.conditions.setUnmounted([])
    h.conditions.send(.volumesChanged)
    await h.expectActive([id])

    h.conditions.setUnmounted([Rig.folder])
    h.conditions.send(.volumesChanged)
    await h.expectWaiting(id, .volumeUnavailable)
    await eventually { await h.engine.paused == [id] }
    h.conditions.setUnmounted([])
    h.conditions.send(.volumesChanged)
    await h.expectActive([id])

    // Paused by the engine itself for the same reason.
    h.conditions.setUnmounted([Rig.folder])
    await h.enginePause(id, .volumeUnavailable)
    await h.expectWaiting(id, .volumeUnavailable)
    h.conditions.setUnmounted([])
    h.conditions.send(.volumesChanged)
    await h.expectActive([id])
}

// MARK: Power

@Test func sleepIsPreventedOnlyWhileSomethingRunsOrProcesses() async throws {
    let h = try await Rig()
    h.post.state.withLock { $0.manual = true }
    #expect(!h.sleep.held)
    let id = await h.add()[0]
    #expect(h.sleep.held)
    await h.expectActive([id])
    await h.queue.pause([id])
    #expect(!h.sleep.held)
    await h.queue.resume([id])
    #expect(h.sleep.held)
    await h.edit { $0.preventSleepWhileDownloading = false }
    #expect(!h.sleep.held)
    await h.edit { $0.preventSleepWhileDownloading = true }

    await h.expectActive([id])
    await h.engine.finish(id)
    await h.expectStatus(id, .processing)
    #expect(h.sleep.held)
    var done = try #require(await h.queue.allJobs().first)
    done.finalPath = Rig.folder + "/file1.bin"
    await eventually { h.post.state.withLock { $0.streams[id] != nil } }
    h.post.send(.done(done), to: id, last: true)
    await h.expectStatus(id, .completed)
    #expect(!h.sleep.held)
}

@Test func quittingReleasesTheActivity() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    await h.queue.shutDown()
    #expect(!h.sleep.held)
}

@Test func sleepCheckpointsAndWakeForgivesTheTimeAsleep() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    h.conditions.send(.willSleep)
    await eventually { await h.engine.checkpoints == 1 }
    await eventually { h.media.state.withLock { $0.checkpoints } == 1 }

    await h.setNetwork(offline)
    await h.advance(20)
    h.conditions.send(.didWake)
    await eventually { await h.engine.stallResets == 1 }
    await settleTasks()
    // The 30 s start again at the wake.
    await h.advance(20)
    #expect(await h.status(id) == .running)
    await h.advance(10)
    await h.expectWaiting(id, .network)
}

// MARK: Live conditions

@Test func liveConditionsReadVolumesAndSpace() async throws {
    let directory = try TemporaryDirectory()
    let (events, continuation) = AsyncStream<SystemEvent>.makeStream()
    let live = LiveSystemConditions(systemEvents: events)
    let folder = directory.url.path(percentEncoded: false)

    #expect(live.volumeAvailable(folder))
    #expect(live.volumeAvailable("/Volumes"))
    #expect(!live.volumeAvailable("/Volumes/macdm-no-such-volume/Downloads"))
    #expect(try #require(live.freeSpace(folder + "/not/yet/made")) > 0)
    #expect(live.freeSpace("/Volumes/macdm-no-such-volume") == nil)

    var states = 0
    for await _ in live.networkUpdates() {
        states += 1
        break
    }
    #expect(states == 1)

    continuation.yield(.didWake)
    continuation.finish()
    var received: [SystemEvent] = []
    for await event in live.systemEvents() { received.append(event) }
    #expect(received == [.didWake])
}

@Test func aSummaryAskedForBeforeLaunchDoesNotStick() async throws {
    var settings = Settings()
    settings.bandwidthWindows = [BandwidthWindow(start: time(0), end: time(0), limit: 7)]
    let queue = QueueController(
        engine: FakeEngine(), media: FakeMedia(), post: FakePost(), jobs: MemoryJobStore(),
        resume: MemoryResumeStore(), secrets: MemorySecretStore(), settings: MemorySettingsStore(settings),
        system: UnrestrictedConditions(), clock: ManualClock())
    _ = await queue.events()
    try await queue.start()
    #expect(await queue.makeSummary().effectiveGlobalLimit == 7)
    await queue.shutDown()
}

// MARK: Too little room to begin with

@Test func Q12_tooLittleRoomAtTheStartWaitsToo() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    h.conditions.setFree(50_000_000)
    await h.engine.send(.probed(ProbeResult(fileName: "a.bin", total: 400_000_000, isRanged: true, finalURL: link("a.bin"))), to: id)
    await h.engine.end(id, with: .failed(.insufficientDiskSpace(needed: 400_000_000, available: 50_000_000), nil))
    await h.expectWaiting(id, .disk)
    #expect(await h.queue.allJobs().first?.lastError == nil)

    await h.advance(30)
    #expect(await h.status(id) == .waiting)
    h.conditions.setFree(500_000_001)
    await h.advance(30)
    await h.expectActive([id])
}

@Test(arguments: [ENOSPC, EDQUOT])
func aFullDiskReportedAsADiskErrorWaits(code: Int32) async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    await h.engine.end(id, with: .failed(.diskError(errno: code), nil))
    await h.expectWaiting(id, .disk)
}

@Test func anyOtherDiskErrorStillFails() async throws {
    let h = try await Rig()
    let id = await h.add()[0]
    await h.expectActive([id])
    await h.engine.end(id, with: .failed(.diskError(errno: EIO), nil))
    await h.expectStatus(id, .failed)
}

// MARK: Removing old completed downloads

@Test func completedDownloadsLeaveTheListAfterTheirDays() async throws {
    let h = try await Rig { $0.removeCompletedAfterDays = 2 }
    let start = h.time.now
    func done(_ name: String, _ age: TimeInterval) -> Job {
        Job(name: name, sources: [Source(url: link(name))], destinationDirectory: Rig.folder,
            finalPath: Rig.folder + "/" + name, status: .completed, completedAt: start.addingTimeInterval(-age))
    }
    let old = done("old", 3 * 86_400), recent = done("recent", 86_400), new = done("new", 0)
    await h.queue.insert([old, recent, new])
    // Inserted after the last look; the timer is due at once for what is already too old.
    await h.advance(1)
    #expect(await h.queue.allJobs().map(\.name) == ["recent", "new"])
    await h.advance(86_400 - 2)
    #expect(await h.queue.allJobs().map(\.name) == ["recent", "new"])
    await h.advance(2)
    #expect(await h.queue.allJobs().map(\.name) == ["new"])

    await h.edit { $0.removeCompletedAfterDays = 0 }
    await h.advance(10 * 86_400)
    #expect(await h.queue.allJobs().map(\.name) == ["new"])
    await h.edit { $0.removeCompletedAfterDays = 1 }
    #expect(await h.queue.allJobs().isEmpty)
}

@Test func unfinishedDownloadsNeverExpire() async throws {
    let h = try await Rig { $0.removeCompletedAfterDays = 1 }
    let id = await h.add()[0]
    await h.expectActive([id])
    await h.queue.pause([id])
    await h.advance(100 * 86_400)
    #expect(await h.status(id) == .paused)
}

@Test func liveConditionsAlwaysHaveAFirstNetworkValue() async {
    let (events, _) = AsyncStream<SystemEvent>.makeStream()
    let updates = LiveSystemConditions(systemEvents: events).networkUpdates()
    var first: NetworkState?
    for await state in updates {
        first = state
        break
    }
    #expect(first != nil)
}
