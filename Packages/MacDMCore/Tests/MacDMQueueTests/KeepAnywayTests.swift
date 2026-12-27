import Foundation
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import Testing

private let found = String(repeating: "c", count: 64)

/// A queue with one job that has just failed its checksum.
private func mismatched() async throws -> (Harness, Job.ID, part: String, TemporaryDirectory) {
    let temporary = try TemporaryDirectory()
    let part = temporary.url.appending(path: "a.bin.macdmpart").path(percentEncoded: false)
    try Data("bytes".utf8).write(to: URL(filePath: part))
    let h = try await Harness.started()
    h.post.state.withLock { $0.manual = true }
    var input = draft("a.bin")
    input.expectedSHA256 = String(repeating: "a", count: 64)
    let id = await h.queue.add([input])[0]
    await h.expectActive([id])
    try h.resume.save(ResumeState(jobID: id, partPath: part, total: 5, segments: [], sources: []))
    await h.engine.end(id, with: .finished(FinishedDownload(jobID: id, partPath: part, bytes: 5)))
    await eventually { h.post.state.withLock { $0.streams[id] != nil } }
    h.post.send(.failed(JobError(code: "checksumMismatch", message: "no"), actualSHA256: found), to: id, last: true)
    await eventually { await h.status(id) == .failed }
    return (h, id, part, temporary)
}

@Test func P4_keepAnywayFinishesTheFileWithoutVerifying() async throws {
    let (h, id, part, temporary) = try await mismatched()
    #expect(await h.job(id)?.verification == .failed(actual: found))

    await h.queue.keepAnyway(id)
    await eventually { h.post.state.withLock { $0.ran.count == 2 && $0.streams[id] != nil } }
    let second = h.post.state.withLock { $0.ran[1] }
    #expect(second.partPath == part)
    #expect(second.job.expectedSHA256 == nil)
    #expect(await h.status(id) == .processing)
    // Asking again while it runs does nothing.
    await h.queue.keepAnyway(id)

    var done = second.job
    done.finalPath = temporary.url.appending(path: "a.bin").path(percentEncoded: false)
    h.post.send(.done(done), to: id, last: true)
    await eventually { await h.status(id) == .completed }
    let job = try #require(await h.job(id))
    #expect(job.verification == .failed(actual: found))
    #expect(job.expectedSHA256 == String(repeating: "a", count: 64))
    #expect(job.warnings == ["Kept although it does not match the SHA-256 you provided."])
    #expect(job.lastError == nil)
    #expect(h.post.state.withLock { $0.ran.count } == 2)
}

@Test func keepAnywayNeedsAKeptPartFile() async throws {
    let (h, id, part, temporary) = try await mismatched()
    defer { withExtendedLifetime(temporary) {} }
    try FileManager.default.removeItem(atPath: part)
    await h.queue.keepAnyway(id)
    #expect(await h.status(id) == .failed)
    #expect(await h.job(id)?.lastError?.code == "partFileMissing")
}

@Test func tryingAgainForgetsTheFailedVerification() async throws {
    let (h, id, _, _) = try await mismatched()
    await h.queue.resume([id])
    #expect(await h.job(id)?.verification == VerificationState.none)
    await h.queue.keepAnyway(id)
    await settleTasks()
    #expect(h.post.state.withLock { $0.ran.count } == 1)
}
