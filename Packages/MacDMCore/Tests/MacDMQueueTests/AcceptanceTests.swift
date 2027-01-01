import Foundation
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import Testing

@Test func Q1_twoRunAtATimeAndTheNextFollowsPriorityThenOrder() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 2 }
    var drafts = (1...5).map { draft("file\($0).bin") }
    drafts[3].priority = 5
    let ids = await h.queue.add(drafts)
    let expected = [ids[3], ids[0], ids[1], ids[2], ids[4]]

    await h.expectActive([expected[0], expected[1]])
    #expect(await h.jobs(in: .running) == [expected[0], expected[1]])
    #expect(await h.jobs(in: .queued).count == 3)

    for index in 2..<5 {
        await h.engine.finish(expected[index - 2])
        await h.expectActive([expected[index - 1], expected[index]])
        #expect(await h.jobs(in: .running).count == 2)
    }
    await h.engine.finish(expected[3])
    await h.engine.finish(expected[4])
    await eventually { await h.jobs(in: .completed).count == 5 }
    #expect(await h.engine.startedIDs.count == 5)
    #expect(h.post.state.withLock { $0.ran.count } == 5)
}

@Test func Q2_zeroMeansUnlimited() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 0 }
    let ids = await h.add(5)
    await h.expectActive(ids)
    #expect(await h.jobs(in: .running).count == 5)
}

@Test func Q3_startNowRunsBeyondTheLimit() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 2 }
    let ids = await h.add(5)
    await h.expectActive([ids[0], ids[1]])

    await h.queue.startNow([ids[2]])
    await h.expectActive([ids[0], ids[1], ids[2]])

    // Not counted: when one of the first two ends, one queued job takes its place.
    await h.engine.finish(ids[0])
    await h.expectActive([ids[1], ids[2], ids[3]])
    // And when the extra one ends, no slot opens.
    await h.engine.finish(ids[2])
    await eventually { await h.status(ids[2]) == .completed }
    await settleTasks()
    await h.expectActive([ids[1], ids[3]])
    #expect(await h.status(ids[4]) == .queued)
}

@Test func Q4_pauseAndResume() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])

    await h.queue.pause([id])
    await h.queue.pause([id])
    #expect(await h.status(id) == .paused)
    #expect(await h.engine.paused == [id])
    #expect(await h.job(id)?.receivedBytes == 40)
    #expect(await h.jobs.jobs.first?.status == .paused)

    await h.queue.resume([id])
    await h.queue.resume([id])
    await h.expectActive([id])
    #expect(await h.status(id) == .running)
    #expect(await h.engine.startedIDs == [id, id])
    #expect(await h.engine.paused == [id])
}

@Test func Q5_duplicateLinkIsRejectedWithTheExistingJob() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]

    let again = JobDraft(url: URL(string: "HTTP://127.0.0.1:9/f/file1.bin#part")!, origin: .clipboard)
    #expect(await h.queue.submit([again]) == [.duplicate(existing: id)])
    #expect(await h.queue.add([again]).isEmpty)
    #expect(await h.queue.allJobs().count == 1)

    await h.expectActive([id])
    await h.engine.finish(id)
    await eventually { await h.status(id) == .completed }
    #expect(await h.queue.submit([again]) == [.duplicateCompleted(existing: id)])
    var allowed = again
    allowed.allowDuplicate = true
    #expect(await h.queue.submit([allowed]).first?.addedID != nil)
}

@Test func Q13_quitCheckpointsAndRelaunchResumes() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 2 }
    let ids = await h.add(3)
    await h.expectActive([ids[0], ids[1]])
    await h.queue.pause([ids[2]])

    await h.queue.shutDown()
    #expect(await Set(h.engine.paused) == [ids[0], ids[1]])
    let saved = await h.jobs.jobs
    #expect(saved.first { $0.id == ids[0] }?.status == .queued)
    #expect(saved.first { $0.id == ids[1] }?.status == .queued)
    #expect(saved.first { $0.id == ids[0] }?.receivedBytes == 40)
    #expect(saved.first { $0.id == ids[2] }?.status == .paused)
    #expect(await h.engine.startedIDs.count == 2)

    let next = Harness(jobStore: h.jobs)
    try await next.queue.start()
    await next.expectActive([ids[0], ids[1]])
    #expect(await next.status(ids[2]) == .paused)
}

@Test func Q14_totalConnectionsAreShared() async throws {
    let h = try await Harness.started {
        $0.maxRunningJobs = 0
        $0.maxTotalConnections = 16
    }
    let ids = await h.add(4)
    await h.expectActive(ids)
    for request in await h.engine.started {
        #expect(request.connectionPolicy == .adaptive(max: 4))
    }

    // Fewer running jobs get a larger share, pushed to the engine.
    await h.queue.pause([ids[0], ids[1]])
    await eventually { await h.engine.policies[ids[2]] == .adaptive(max: 8) }
    await eventually { await h.engine.policies[ids[3]] == .adaptive(max: 8) }

    // Lifting the cap restores the job's own policy.
    try await h.settings.update { $0.maxTotalConnections = 0 }
    await h.queue.settingsDidChange()
    #expect(await h.engine.policies[ids[2]] == .default)
}

/// The ceiling of adaptive downloads is the owner's setting, also for downloads that are running.
@Test func Q14_theAdaptiveCeilingFollowsTheSetting() async throws {
    let h = try await Harness.started { $0.adaptiveMaximum = 128 }
    let ids = await h.add(2)
    await h.expectActive(ids)
    for request in await h.engine.started { #expect(request.connectionPolicy == .adaptive(max: 128)) }

    await h.queue.update(ids[1], .connectionPolicy(.fixed(6)))
    await eventually { await h.engine.policies[ids[1]] == .fixed(6) }
    try await h.settings.update { $0.adaptiveMaximum = 256 }
    await h.queue.settingsDidChange()
    #expect(await h.engine.policies[ids[0]] == .adaptive(max: 256))
    #expect(await h.engine.policies[ids[1]] == .fixed(6))

    // The total, when it is capped, still comes first.
    try await h.settings.update { $0.maxTotalConnections = 64 }
    await h.queue.settingsDidChange()
    #expect(await h.engine.policies[ids[0]] == .adaptive(max: 32))
    #expect(await h.engine.policies[ids[1]] == .fixed(6))
}

@Test func Q15_moveChangesTheStartOrder() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 1 }
    let ids = await h.add(4)
    await h.expectActive([ids[0]])

    await h.queue.move([ids[3]], before: ids[1])
    #expect(await h.queue.allJobs().map(\.id) == [ids[0], ids[3], ids[1], ids[2]])
    await h.queue.move([ids[1]], before: nil)
    #expect(await h.queue.allJobs().map(\.id) == [ids[0], ids[3], ids[2], ids[1]])
    await h.queue.move([ids[2], ids[1]], before: ids[2])
    #expect(await h.queue.allJobs().map(\.id) == [ids[0], ids[3], ids[2], ids[1]])

    await h.engine.finish(ids[0])
    await h.expectActive([ids[3]])
    await h.engine.finish(ids[3])
    await h.expectActive([ids[2]])
}
