import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMQueue

// Automatic retries of a failure that may pass (spec/04 section 2).

private let outage = EngineError.network(code: -1001, host: "127.0.0.1")

private func state(_ id: Job.ID, received: Int64) -> ResumeState {
    ResumeState(jobID: id, partPath: "/nowhere/file.macdmpart", total: 100,
                segments: [Segment(start: 0, end: 100, cursor: received)])
}

extension Harness {
    /// Ends the running job with the failure and waits until it waits for the retry with this number.
    fileprivate func fail(_ id: Job.ID, _ error: EngineError = outage, received: Int64? = nil, attempt: Int,
                          sourceLocation: SourceLocation = #_sourceLocation) async {
        await engine.end(id, with: .failed(error, received.map { state(id, received: $0) }))
        await eventually(sourceLocation: sourceLocation) { await queue.activities[id]?.retry?.attempt == attempt }
        await settleTasks()
    }

    fileprivate func retryNote(_ id: Job.ID) async -> RetryNote? { await queue.activities[id]?.retry }
    fileprivate func waitReason(_ id: Job.ID) async -> WaitReason? { await queue.activities[id]?.waitReason }
    fileprivate var started: Int { get async { await engine.startedIDs.count } }
}

@Test func theWaitsGrowAndStopGrowingAtTenMinutes() {
    let seconds = (1...15).map { RetryPlan.delay(before: $0) }
    #expect(seconds == [5, 10, 20, 40, 80, 160, 320, 600, 600, 600, 600, 600, 600, 600, 600].map { Duration.seconds($0) })
    #expect(RetryPlan.maximum == 15)
    #expect(RetryPlan.delay(before: 0) == .seconds(5) && RetryPlan.delay(before: 1_000) == .seconds(600))
}

@Test func anOutageIsRiddenOutWithFifteenRetries() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])

    for attempt in 1...15 {
        await h.fail(id, attempt: attempt)
        // It waits; it has not failed, and it says why and for how long.
        #expect(await h.status(id) == .waiting)
        #expect(await h.waitReason(id) == .retry)
        #expect(await h.job(id)?.lastError?.code == "network")
        #expect(await h.retryNote(id)?.limit == 15)

        let delay = RetryPlan.delay(before: attempt)
        await h.clock.advance(by: delay - .seconds(1))
        await settleTasks()
        #expect(await h.status(id) == .waiting, "retry \(attempt) came early")
        await h.clock.advance(by: .seconds(1))
        await eventually { await h.engine.startedIDs.count == attempt + 1 }
        #expect(await h.status(id) == .running)
        #expect(await h.job(id)?.lastError == nil)
        #expect(await h.retryNote(id) == nil)
    }

    // Enough: now it has failed, and stays so.
    await h.engine.end(id, with: .failed(outage, nil))
    await eventually { await h.status(id) == .failed }
    #expect(await h.job(id)?.lastError?.code == "network")
    await h.clock.advance(by: .seconds(7_200))
    await settleTasks()
    #expect(await h.status(id) == .failed)
    #expect(await h.engine.startedIDs.count == 16)

    // The owner's Retry begins a new row of them.
    await h.queue.resume([id])
    await eventually { await h.engine.startedIDs.count == 17 }
    await h.fail(id, attempt: 1)
}

@Test func whatArrivedInBetweenStartsTheCountAgain() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])

    func again(_ started: Int, after attempt: Int) async {
        await h.clock.advance(by: RetryPlan.delay(before: attempt))
        await eventually { await h.engine.startedIDs.count == started }
    }
    await h.fail(id, received: 40, attempt: 1)
    await again(2, after: 1)
    // Nothing more came: the second in a row.
    await h.fail(id, received: 40, attempt: 2)
    await again(3, after: 2)
    // The server answered in between, so this is the first again.
    await h.fail(id, received: 70, attempt: 1)
    #expect(await h.job(id)?.receivedBytes == 70)
}

@Test func whatDoesNotPassFailsAtOnce() async throws {
    let passing: [EngineError] = [.stalled, outage, .protocolViolation("x"), .protocolViolation(EngineError.brokenOff),
             .httpStatus(503, host: "h"), .httpStatus(500, host: "h"), .httpStatus(429, host: "h"), .httpStatus(408, host: "h"),
             .network(code: -1009, host: "h"), .network(code: -1200, host: "h")]
    for error in passing { #expect(error.isTransient, "\(error)") }
    let lasting: [EngineError] = [.resourceChanged, .linkExpired(host: "h"), .authenticationRequired(host: "h"), .tooManyRedirects,
             .allSourcesDead, .httpStatus(404, host: "h"), .httpStatus(403, host: "h"), .diskError(errno: 5),
             .permissionDenied(path: "/x"), .network(code: -1202, host: "h"), .network(code: -1002, host: "h"),
             .invalidURL]
    for error in lasting { #expect(!error.isTransient, "\(error)") }

    let h = try await Harness.started()
    let ids = await h.add(2)
    await h.expectActive(ids)
    await h.engine.end(ids[0], with: .failed(.httpStatus(404, host: "127.0.0.1"), nil))
    await h.engine.end(ids[1], with: .failed(.httpStatus(503, host: "127.0.0.1"), nil))
    await eventually { await h.status(ids[0]) == .failed }
    await eventually { await h.status(ids[1]) == .waiting }
    #expect(await h.retryNote(ids[0]) == nil)
    #expect(await h.retryNote(ids[1])?.attempt == 1)
}

@Test func theOwnerNeedNotWaitForTheRetry() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.fail(id, attempt: 1)
    await h.clock.advance(by: RetryPlan.delay(before: 1))
    await eventually { await h.engine.startedIDs.count == 2 }
    await h.fail(id, attempt: 2)

    // Resume tries now, and what follows is counted from the start.
    await h.queue.resume([id])
    await eventually { await h.engine.startedIDs.count == 3 }
    #expect(await h.job(id)?.lastError == nil)
    #expect(await h.retryNote(id) == nil)
    await h.fail(id, attempt: 1)

    // The retry that was put off does not come as well.
    await h.queue.pause([id])
    #expect(await h.status(id) == .paused)
    await h.clock.advance(by: .seconds(3_600))
    await settleTasks()
    #expect(await h.started == 3)
    #expect(await h.status(id) == .paused)

    // Removed while it waits: nothing is left of it.
    await h.queue.resume([id])
    await eventually { await h.engine.startedIDs.count == 4 }
    await h.fail(id, attempt: 1)
    await h.queue.remove([id], partFile: .delete)
    await h.clock.advance(by: .seconds(3_600))
    await settleTasks()
    #expect(await h.queue.allJobs().isEmpty)
    #expect(await h.started == 4)
    #expect(await h.queue.retryCounts.isEmpty)
    #expect(await h.queue.retryNotes.isEmpty)
    #expect(await h.queue.retries.isEmpty)
}
