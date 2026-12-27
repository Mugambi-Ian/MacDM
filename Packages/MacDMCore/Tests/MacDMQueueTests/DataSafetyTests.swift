import Foundation
import MacDMModels
@testable import MacDMQueue
import MacDMTestSupport
import Testing

// What a crash, a late event, or a changed link must not do to the owner's files.

/// A job as the list has it when the app died during post-processing.
private func processed(_ name: String, in folder: URL, bytes: Int64, startedAt: Date) -> Job {
    var job = Job(name: name, sources: [Source(url: link(name))], destinationDirectory: folder.path(percentEncoded: false),
                  totalBytes: bytes, receivedBytes: bytes)
    job.status = .processing
    job.startedAt = startedAt
    return job
}

@Test func crashAfterTheFinalRenameKeepsTheFile() async throws {
    let directory = try TemporaryDirectory()
    let folder = directory.url
    let old = Date.now.addingTimeInterval(-60)
    // Someone else's file has the name, so the download got a number.
    try Data(count: 7).write(to: folder.appending(path: "a.bin"))
    try Data(count: 10).write(to: folder.appending(path: "a (1).bin"))
    let sorted = folder.appending(path: "Video", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sorted, withIntermediateDirectories: true)
    try Data(count: 20).write(to: sorted.appending(path: "b.mp4"))
    let a = processed("a.bin", in: folder, bytes: 10, startedAt: old)
    let b = processed("b.mp4", in: folder, bytes: 20, startedAt: old)

    let h = try await Harness.started(jobs: [a, b])
    #expect(await h.status(a.id) == .completed)
    #expect(await h.job(a.id)?.finalPath == folder.appending(path: "a (1).bin").path(percentEncoded: false))
    #expect(await h.job(a.id)?.name == "a (1).bin")
    #expect(await h.job(a.id)?.completedAt != nil)
    #expect(await h.job(a.id)?.warnings.count == 1)
    #expect(await h.job(b.id)?.finalPath == sorted.appending(path: "b.mp4").path(percentEncoded: false))
    await settleTasks()
    #expect(await h.engine.startedIDs.isEmpty)
    #expect(await h.jobs.jobs.allSatisfy { $0.status == .completed })
}

@Test func onlyTheDownloadedFileCountsAfterACrash() async throws {
    let directory = try TemporaryDirectory()
    let folder = directory.url
    for name in ["size.bin", "older.bin", "saved.bin", "taken.bin"] { try Data(count: 10).write(to: folder.appending(path: name)) }
    let old = Date.now.addingTimeInterval(-60)
    let size = processed("size.bin", in: folder, bytes: 11, startedAt: old)
    // There before the download began.
    let older = processed("older.bin", in: folder, bytes: 10, startedAt: Date.now.addingTimeInterval(60))
    // Its progress is still there, so the rename had not happened.
    let saved = processed("saved.bin", in: folder, bytes: 10, startedAt: old)
    // Another job's file.
    let taken = processed("taken.bin", in: folder, bytes: 10, startedAt: old)
    var owner = processed("taken.bin", in: folder, bytes: 10, startedAt: old)
    owner.status = .completed
    owner.finalPath = folder.appending(path: "taken.bin").path(percentEncoded: false)
    let h = Harness(jobs: [size, older, saved, taken, owner]) { $0.maxRunningJobs = 0 }
    try h.resume.save(ResumeState(jobID: saved.id, partPath: folder.path(percentEncoded: false) + "/saved.bin.macdmpart", total: 10,
                                  segments: [Segment(start: 0, end: 10, cursor: 10)]))
    try await h.queue.start()
    await h.expectActive([size.id, older.id, saved.id, taken.id])
}

/// The disk came back before the engine reported it gone, so no further event says so.
@Test func resumeLiftsAHoldForAMissingVolume() async throws {
    let rig = try await Rig()
    let id = await rig.add()[0]
    await rig.expectActive([id])
    await rig.enginePause(id, .volumeUnavailable)
    await rig.expectStatus(id, .waiting)
    await rig.queue.resume([id])
    await rig.expectActive([id])
}

@Test func aVolumeThatIsBackNeedsNoFurtherEvent() async throws {
    let rig = try await Rig()
    let id = await rig.add()[0]
    await rig.expectActive([id])
    await rig.enginePause(id, .volumeUnavailable)
    await rig.expectStatus(id, .waiting)
    await rig.advance(31)
    await rig.expectActive([id])
}

@Test func updateLinkComparesDatesWhenTheTagsAreWeak() async throws {
    let h = try await Harness.started()
    let id = await pausedWithProgress(h, etag: "W/\"1\"", lastModified: "Thu, 01 Jan 2026 00:00:00 GMT")
    await h.engine.setProbeResult(ProbeResult(fileName: "a.bin", total: 100, isRanged: true, etag: "W/\"2\"",
                                              lastModified: "Fri, 02 Jan 2026 00:00:00 GMT", finalURL: link("new")))
    await #expect(throws: EngineError.sourceMismatch) { try await h.queue.updateLink(id, newURL: link("new")) }
}

/// With nothing to compare, the engine compares the bytes, but only for a link the sidecar does not know.
@Test func updateLinkLeavesAnUnprovenLinkToTheEngine() async throws {
    for (saved, new) in [("W/\"1\"", "W/\"2\""), (nil, "\"2\""), ("\"1\"", nil)] as [(String?, String?)] {
        let h = try await Harness.started()
        let id = await pausedWithProgress(h, etag: saved, lastModified: nil)
        let before = try h.resume.load(id)
        await h.engine.setProbeResult(ProbeResult(fileName: "a.bin", total: 100, isRanged: true, etag: new, finalURL: link("new")))
        try await h.queue.updateLink(id, newURL: link("new"))
        #expect(await h.job(id)?.primaryURL == link("new"))
        #expect(try h.resume.load(id) == before)
    }
}

private func pausedWithProgress(_ h: Harness, etag: String?, lastModified: String?) async -> Job.ID {
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.queue.pause([id])
    try? h.resume.save(ResumeState(
        jobID: id, partPath: "/nowhere/a.bin.macdmpart", total: 100, etag: etag, lastModified: lastModified,
        segments: [Segment(start: 0, end: 100, cursor: 40)],
        sources: [SourceResume(originalURL: link("file1.bin"), etag: etag, lastModified: lastModified)]))
    return id
}
