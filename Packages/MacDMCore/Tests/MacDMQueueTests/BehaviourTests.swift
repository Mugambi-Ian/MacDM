import Foundation
import MacDMModels
import MacDMQueue
import MacDMTestSupport
import Testing

// MARK: Adding and launching

@Test func draftBecomesAJobWithSecretsOutOfSight() async throws {
    let h = try await Harness.started()
    var input = JobDraft(url: URL(string: "http://user:pw@127.0.0.1:9/a%20b.zip")!, origin: .manual,
                         mirrors: [link("a b.zip"), URL(string: "ftp://127.0.0.1/x")!], startPaused: true)
    input.secrets.cookie = "session=1"
    input.request.headers = [HTTPHeader(name: "Range", value: "bytes=0-"), HTTPHeader(name: "X-Test", value: "1")]
    input.expectedSHA256 = String(repeating: "AB", count: 32)
    let id = await h.queue.add([input])[0]
    let job = try #require(await h.job(id))

    #expect(job.status == .paused)
    #expect(job.name == "a b.zip")
    #expect(job.category == .archives)
    #expect(job.primaryURL?.absoluteString == "http://127.0.0.1:9/a%20b.zip")
    #expect(job.sources.count == 2)
    #expect(job.request.headers == [HTTPHeader(name: "X-Test", value: "1")])
    #expect(job.request.hasCookie && job.request.hasAuthorization)
    #expect(job.expectedSHA256 == String(repeating: "ab", count: 32))
    #expect(try h.secrets.jobSecrets(id).cookie == "session=1")
    #expect(try h.secrets.jobSecrets(id).authorization == JobSecrets.basic(user: "user", password: "pw"))
    #expect(await h.jobs.jobs == [job])
    await settleTasks()
    #expect(await h.engine.startedIDs.isEmpty)
}

@Test func unacceptableDraftsAreRejected() async throws {
    let h = try await Harness.started()
    var badHash = draft("x.bin")
    badHash.expectedSHA256 = "nope"
    var badFolder = draft("y.bin")
    badFolder.destinationDirectory = "relative/folder"
    let outcomes = await h.queue.submit([
        JobDraft(url: URL(string: "ftp://127.0.0.1/x")!, origin: .manual),
        JobDraft(url: URL(string: "http:///nohost")!, origin: .manual),
        badHash, badFolder,
    ])
    #expect(outcomes.count == 4)
    #expect(outcomes.allSatisfy { if case .rejected = $0 { true } else { false } })
    #expect(await h.queue.allJobs().isEmpty)
}

@Test func archiveMembersShareASetID() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 1 }
    let ids = await h.queue.add([draft("x.part1.rar"), draft("x.part2.rar"), draft("lone.zip")])
    let first = await h.job(ids[0])?.archiveSetID
    #expect(first != nil)
    #expect(await h.job(ids[1])?.archiveSetID == first)
    #expect(await h.job(ids[2])?.archiveSetID == nil)
}

@Test func loadedJobsAreRecoveredAndTheSidecarIsHandedToTheEngine() async throws {
    var interrupted = Job(name: "a.bin", sources: [Source(url: link("a.bin"))], destinationDirectory: "/nowhere")
    interrupted.status = .running
    var paused = Job(name: "b.bin", sources: [Source(url: link("b.bin"))], destinationDirectory: "/nowhere")
    paused.status = .paused
    let h = Harness(jobs: [interrupted, paused])
    let sidecar = ResumeState(jobID: interrupted.id, partPath: "/nowhere/a.bin.macdmpart", total: 10,
                              segments: [Segment(start: 0, end: 10, cursor: 3)])
    try h.resume.save(sidecar)
    try await h.queue.start()
    try await h.queue.start()

    await h.expectActive([interrupted.id])
    #expect(await h.engine.resumeStates[interrupted.id] == .some(sidecar))
    #expect(await h.status(paused.id) == .paused)
}

@Test func insertKeepsIdsAndStatusAndIgnoresKnownOnes() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    var imported = Job(name: "c.bin", sources: [Source(url: link("c.bin"))], destinationDirectory: "/nowhere",
                       queueIndex: 1)
    imported.status = .paused
    var copy = try #require(await h.job(id))
    copy.name = "other.bin"
    await h.queue.insert([imported, copy])

    #expect(await h.queue.allJobs().map(\.id) == [id, imported.id])
    #expect(await h.status(imported.id) == .paused)
    #expect(await h.job(id)?.name == "file1.bin")
}

// MARK: Engine events

@Test func probeAndProgressUpdateTheJob() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.send(.probed(ProbeResult(fileName: "real.mp4", total: 500, isRanged: true,
                                            finalURL: link("real.mp4"))), to: id)
    await h.engine.send(.progress(JobProgress(jobID: id, received: 200, total: 500, bytesPerSecond: 50)), to: id)
    await h.engine.send(.warning(.notResumable), to: id)

    await eventually { await h.job(id)?.warnings.count == 1 }
    let job = try #require(await h.job(id))
    #expect(job.name == "real.mp4")
    #expect(job.category == .video)
    #expect(job.totalBytes == 500)
    #expect(job.receivedBytes == 200)
}

@Test func failureIsRecordedAndStalledIsRetriedOnce() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])

    await h.engine.end(id, with: .failed(.stalled, nil))
    await eventually { await h.status(id) == .failed }
    #expect(await h.job(id)?.lastError?.code == "stalled")

    // The summary's cooldown, started by the add, and the retry.
    await eventually { h.clock.sleeperCount == 2 }
    await h.clock.advance(by: .seconds(299))
    #expect(await h.status(id) == .failed)
    await h.clock.advance(by: .seconds(1))
    await h.expectActive([id])

    await h.engine.end(id, with: .failed(.stalled, nil))
    await eventually { await h.status(id) == .failed }
    await h.clock.advance(by: .seconds(600))
    await settleTasks()
    #expect(await h.status(id) == .failed)
    #expect(await h.engine.startedIDs.count == 2)
}

@Test func fatalFailureIsNotRetriedAndPauseCancelsAPendingRetry() async throws {
    let h = try await Harness.started()
    let ids = await h.add(2)
    await h.expectActive(ids)
    await h.engine.end(ids[0], with: .failed(.resourceChanged, nil))
    await h.engine.end(ids[1], with: .failed(.stalled, nil))
    await eventually { await h.jobs(in: .failed).count == 2 }

    await h.queue.pause(ids)
    #expect(await h.status(ids[0]) == .failed)
    #expect(await h.status(ids[1]) == .paused)
    await h.clock.advance(by: .seconds(600))
    await settleTasks()
    #expect(await h.engine.startedIDs.count == 2)

    await h.queue.resume([ids[0]])
    #expect(await h.job(ids[0])?.lastError == nil)
    await h.expectActive([ids[0]])
}

@Test func aStreamThatJustEndsFailsTheJob() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.endSilently(id)
    await eventually { await h.status(id) == .failed }
    #expect(await h.job(id)?.lastError?.code == "interrupted")
}

@Test func unreadableSidecarFailsInsteadOfStartingOver() async throws {
    struct Broken: ResumeStoring {
        func load(_ id: Job.ID) throws -> ResumeState? { throw CocoaError(.fileReadCorruptFile) }
        func save(_ state: ResumeState) throws {}
        func delete(_ id: Job.ID) {}
    }
    let h = Harness()
    let queue = QueueController(engine: h.engine, media: h.media, post: h.post, jobs: h.jobs, resume: Broken(),
                                secrets: h.secrets, settings: h.settings, system: UnrestrictedConditions(),
                                clock: h.clock)
    try await queue.start()
    let id = await queue.add([draft("a.bin")])[0]
    await eventually { await queue.allJobs().first?.status == .failed }
    #expect(await queue.allJobs().first?.lastError?.code == "resumeDataInvalid")
    #expect(await h.engine.startedIDs.isEmpty)
    #expect(await queue.allJobs().first?.id == id)
}

@Test func enginePauseForAFullDiskWaitsUntilTheOwnerResumes() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 1 }
    let ids = await h.add(2)
    await h.expectActive([ids[0]])
    await h.engine.send(.warning(.pausing(.diskFull(needed: 10, available: 1))), to: ids[0])
    await h.engine.end(ids[0], with: .paused(ResumeState(jobID: ids[0], partPath: "/x.macdmpart", total: 10,
                                                         segments: [Segment(start: 0, end: 10, cursor: 5)])))
    await h.expectActive([ids[1]])
    #expect(await h.status(ids[0]) == .waiting)
    #expect(await h.job(ids[0])?.receivedBytes == 5)

    await h.engine.finish(ids[1])
    await eventually { await h.status(ids[1]) == .completed }
    await settleTasks()
    #expect(await h.status(ids[0]) == .waiting)

    await h.queue.resumeAll()
    await h.expectActive([ids[0]])
}

// MARK: Post-processing

@Test func processingFreesTheSlotAndFollowsThePostProcessor() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 1 }
    h.post.state.withLock { $0.manual = true }
    let ids = await h.add(2)
    await h.expectActive([ids[0]])
    await h.engine.finish(ids[0], bytes: 77)

    await h.expectActive([ids[1]])
    #expect(await h.status(ids[0]) == .processing)
    #expect(await h.job(ids[0])?.receivedBytes == 77)

    // Not allowed while processing.
    await h.queue.pause([ids[0]])
    await h.queue.restart([ids[0]])
    #expect(await h.status(ids[0]) == .processing)

    await eventually { h.post.state.withLock { $0.streams[ids[0]] != nil } }
    h.post.send(.stage(.finalising), to: ids[0])
    h.post.send(.warning("Kept both files."), to: ids[0])
    var done = try #require(await h.job(ids[0]))
    done.finalPath = "/nowhere/downloads/file1 (1).bin"
    done.name = "file1 (1).bin"
    h.post.send(.done(done), to: ids[0], last: true)

    await eventually { await h.status(ids[0]) == .completed }
    let job = try #require(await h.job(ids[0]))
    #expect(job.finalPath == "/nowhere/downloads/file1 (1).bin")
    #expect(job.name == "file1 (1).bin")
    #expect(job.completedAt != nil)
    #expect(job.warnings == ["Kept both files."])
}

@Test func postProcessingFailureFailsTheJob() async throws {
    let h = try await Harness.started()
    h.post.state.withLock { $0.manual = true }
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.finish(id)
    await eventually { h.post.state.withLock { $0.streams[id] != nil } }
    h.post.send(.failed(JobError(code: "checksumMismatch", message: "Wrong.")), to: id, last: true)
    await eventually { await h.status(id) == .failed }
    #expect(await h.job(id)?.lastError?.code == "checksumMismatch")
}

@Test func quitDuringPostProcessingLeavesItToBeRecovered() async throws {
    let h = try await Harness.started()
    h.post.state.withLock { $0.manual = true }
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.finish(id)
    await eventually { h.post.state.withLock { $0.streams[id] != nil } }
    await h.queue.shutDown()
    #expect(h.post.state.withLock { $0.cancelled } == [id])
    #expect(await h.jobs.jobs.first?.status == .processing)
}

// MARK: Media

@Test func mediaJobsGoToTheMediaDownloader() async throws {
    let h = try await Harness.started(streamingVideo: true)
    h.post.state.withLock { $0.manual = true }
    let id = await h.queue.add([draft("show.m3u8")])[0]
    await eventually { h.media.state.withLock { !$0.started.isEmpty } }
    #expect(await h.job(id)?.kind == .hls)
    #expect(await h.job(id)?.name == "show.mp4")

    h.media.send(.merging(fraction: 0.5), to: id)
    await eventually { await h.status(id) == .processing }
    h.media.send(.finished(FinishedDownload(jobID: id, partPath: "/nowhere/show.mp4.macdmpart", bytes: 9)), to: id)
    h.media.end(id)
    await eventually { h.post.state.withLock { $0.streams[id] != nil } }
    #expect(await h.engine.startedIDs.isEmpty)

    let other = await h.queue.add([draft("other.mpd")])[0]
    await eventually { h.media.state.withLock { $0.started.count == 2 } }
    await h.queue.pause([other])
    #expect(h.media.state.withLock { $0.paused } == [other])
    #expect(await h.engine.paused.isEmpty)
}

/// The media downloader may fall back from MP4 to MKV; the part file's extension says what it is.
@Test(arguments: [
    ("show.mp4", "show.macdmpart.mkv", "show.mkv"), ("show.mkv", "show.macdmpart.mp4", "show.mp4"), ("Show.MKV", "Show.macdmpart.mkv", "Show.MKV"),
    ("show", "show.macdmpart.mp4", "show.mp4"), ("Vol. 2", "Vol. 2.macdmpart.mkv", "Vol. 2.mkv"),
    // Not something the media downloader makes: the name stays.
    ("show.mp4", "show.mp4.macdmpart", "show.mp4"), ("show.mp4", "show.macdmpart.sh", "show.mp4"),
])
func theNameTakesTheContainerOfTheFinishedFile(name: String, part: String, expected: String) async throws {
    let h = try await Harness.started(streamingVideo: true)
    var show = draft("show.mpd")
    show.name = name
    let id = await h.queue.add([show])[0]
    await eventually { h.media.state.withLock { !$0.started.isEmpty } }
    #expect(await h.job(id)?.kind == .dash)
    h.media.send(.finished(FinishedDownload(jobID: id, partPath: "/nowhere/\(part)", bytes: 9)), to: id)
    h.media.end(id)
    await eventually { await h.status(id) == .completed }
    // Post-processing got the right name, too: it is the one that names the file.
    #expect(h.post.state.withLock { $0.ran.map(\.job.name) } == [expected])
    #expect(await h.job(id)?.name == expected)
    #expect(await h.job(id)?.category == .video)
}

@Test func anOrdinaryDownloadKeepsItsName() async throws {
    let h = try await Harness.started()
    let id = await h.queue.add([draft("odd.mp4")])[0]
    await h.expectActive([id])
    await h.engine.end(id, with: .finished(FinishedDownload(jobID: id, partPath: "/nowhere/odd.macdmpart.mkv", bytes: 9)))
    await eventually { await h.status(id) == .completed }
    #expect(await h.job(id)?.name == "odd.mp4")
}

@Test func torrentJobsFailCleanlyUntilTheyAreWired() async throws {
    let h = try await Harness.started()
    var torrent = draft("t.torrent")
    torrent.kind = .torrent
    let id = await h.queue.add([torrent])[0]
    await eventually { await h.status(id) == .failed }
    #expect(await h.job(id)?.lastError?.code == "torrentNotWired")
    #expect(await h.job(id)?.media == nil)
    #expect(h.media.state.withLock { $0.started.isEmpty })
    #expect(await h.engine.startedIDs.isEmpty)
}

// MARK: Stopping, removing, restarting

@Test func pauseWhileTheEngineIsStillStartingStopsItAfterwards() async throws {
    let h = try await Harness.started()
    await h.engine.holdNextStarts()
    let id = await h.add(1)[0]
    await eventually { await h.engine.startsHeld == 1 }

    async let pausing: Void = h.queue.pause([id])
    await eventually { await h.status(id) == .paused }
    await h.engine.releaseStarts()
    await pausing
    #expect(await h.engine.paused == [id])
    #expect(await h.engine.active.isEmpty)
    #expect(await h.status(id) == .paused)
}

@Test func removeWhileTheEngineIsStillStartingCancelsIt() async throws {
    let h = try await Harness.started()
    await h.engine.holdNextStarts()
    let id = await h.add(1)[0]
    await eventually { await h.engine.startsHeld == 1 }

    async let removing: Void = h.queue.remove([id], partFile: .delete)
    await eventually { await h.queue.allJobs().isEmpty }
    await h.engine.releaseStarts()
    await removing
    #expect(await h.engine.cancelled.map(\.id) == [id])
    #expect(await h.engine.active.isEmpty)
}

@Test func pauseThenResumeAtOnceStartsOnlyAfterThePauseIsDone() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    async let pausing: Void = h.queue.pause([id])
    await eventually { await h.status(id) == .paused }
    await h.queue.resume([id])
    await pausing
    await h.expectActive([id])
    #expect(await h.status(id) == .running)
    #expect(await h.engine.startedIDs == [id, id])
}

@Test func pauseAllStartsNothingElse() async throws {
    let h = try await Harness.started { $0.maxRunningJobs = 2 }
    let ids = await h.add(5)
    await h.expectActive([ids[0], ids[1]])
    await h.queue.pauseAll()
    #expect(await h.jobs(in: .paused).count == 5)
    #expect(await h.engine.startedIDs.count == 2)
}

@Test(arguments: [PartFileDisposition.keep, .delete])
func removeCancelsAndDeletesOnlyWhatWasAsked(_ disposition: PartFileDisposition) async throws {
    let h = try await Harness.started()
    let folder = try TemporaryDirectory()
    let part = folder.url.appending(path: "a.bin.macdmpart")
    let other = folder.url.appending(path: "a.bin")
    try Data([1]).write(to: part)
    try Data([2]).write(to: other)
    var input = draft("a.bin")
    input.secrets.cookie = "c"
    let id = await h.queue.add([input])[0]
    await h.expectActive([id])
    try h.resume.save(ResumeState(jobID: id, partPath: part.path(percentEncoded: false), total: 1, segments: []))

    await h.queue.remove([id], partFile: disposition)
    await h.queue.remove([id], partFile: disposition)
    #expect(await h.queue.allJobs().isEmpty)
    #expect(await h.jobs.jobs.isEmpty)
    #expect(await h.engine.cancelled.map(\.id) == [id])
    #expect(await h.engine.cancelled.first?.deletePartFile == (disposition == .delete))
    #expect(try h.resume.load(id) == nil)
    #expect(try h.secrets.jobSecrets(id).isEmpty)
    #expect(FileManager.default.fileExists(atPath: part.path) == (disposition == .keep))
    #expect(FileManager.default.fileExists(atPath: other.path))
}

@Test func aSidecarPathThatIsNotAPartFileIsNeverDeleted() async throws {
    let h = try await Harness.started()
    let folder = try TemporaryDirectory()
    let file = folder.url.appending(path: "keep.txt")
    try Data([1]).write(to: file)
    var input = draft("a.bin")
    input.startPaused = true
    let id = await h.queue.add([input])[0]
    try h.resume.save(ResumeState(jobID: id, partPath: file.path(percentEncoded: false), total: 1, segments: []))
    await h.queue.remove([id], partFile: .delete)
    #expect(FileManager.default.fileExists(atPath: file.path))
}

@Test func restartStartsFromZero() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.send(.progress(JobProgress(jobID: id, received: 60, total: 100)), to: id)
    try h.resume.save(ResumeState(jobID: id, partPath: "/nowhere/a.macdmpart", total: 100, segments: []))

    await h.queue.restart([id])
    await eventually { await h.engine.startedIDs.count == 2 }
    #expect(await h.engine.cancelled.map(\.deletePartFile) == [true])
    #expect(await h.engine.resumeStates[id] == .some(nil))
    #expect(await h.status(id) == .running)
    #expect(await h.job(id)?.receivedBytes == 0)
}

// MARK: Editing, limits, links

@Test func editsAreAppliedAndLimitsPushed() async throws {
    let h = try await Harness.started {
        $0.globalLimit = 1_000
        $0.limitEnabled = true
        $0.defaultJobLimit = 300
    }
    let id = await h.add(1)[0]
    await h.expectActive([id])
    #expect(await h.engine.limits.last?.global == 1_000)
    #expect(await h.engine.limits.last?.perJob == [id: 300])
    #expect(await h.engine.started.first?.speedLimit == 300)

    await h.queue.update(id, .speedLimit(50))
    #expect(await h.engine.limits.last?.perJob == [id: 50])
    await h.queue.update(id, .name("new/name.mp3"))
    #expect(await h.job(id)?.name == "new-name.mp3")
    #expect(await h.job(id)?.explicitName == true)
    #expect(await h.job(id)?.category == .music)
    await h.queue.update(id, .category(.other))
    await h.queue.update(id, .name("x.zip"))
    #expect(await h.job(id)?.category == .other)
    await h.queue.update(id, .secrets(JobSecrets(cookie: "k")))
    #expect(await h.job(id)?.request.hasCookie == true)
    await h.queue.update(id, .destinationDirectory("/elsewhere"))
    #expect(await h.job(id)?.destinationDirectory == "/nowhere/downloads")
    await h.queue.setPriority([id], 3)
    #expect(await h.job(id)?.priority == 3)
}

@Test func updateLinkKeepsProgressOnlyForTheSameFile() async throws {
    let h = try await Harness.started()
    var input = draft("a.bin")
    input.startPaused = true
    let id = await h.queue.add([input])[0]
    try h.resume.save(ResumeState(jobID: id, partPath: "/nowhere/a.bin.macdmpart", total: 100, etag: "\"v1\"",
                                  segments: []))
    let fresh = link("fresh.bin")

    await h.engine.setProbeResult(ProbeResult(fileName: "a.bin", total: 99, isRanged: true, finalURL: fresh))
    await #expect(throws: EngineError.sourceMismatch) { try await h.queue.updateLink(id, newURL: fresh) }
    await h.engine.setProbeResult(ProbeResult(fileName: "a.bin", total: 100, isRanged: true, etag: "\"v2\"", finalURL: fresh))
    await #expect(throws: EngineError.sourceMismatch) { try await h.queue.updateLink(id, newURL: fresh) }
    #expect(await h.job(id)?.primaryURL == link("a.bin"))

    await h.engine.setProbeResult(ProbeResult(fileName: "a.bin", total: 100, isRanged: true, etag: "\"v1\"", finalURL: fresh))
    try await h.queue.updateLink(id, newURL: fresh)
    #expect(await h.job(id)?.primaryURL == fresh)
    #expect(try h.resume.load(id)?.sources.first?.originalURL == fresh)
    await #expect(throws: EngineError.invalidURL) {
        try await h.queue.updateLink(id, newURL: URL(string: "file:///etc/hosts")!)
    }
    await #expect(throws: EngineError.jobNotFound) { try await h.queue.updateLink(UUID(), newURL: fresh) }
}

@Test func updateLinkOnARunningJobGoesThroughTheEngine() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    try await h.queue.updateLink(id, newURL: link("fresh.bin"))
    #expect(await h.engine.replaced.map(\.new) == [link("fresh.bin")])
    #expect(await h.job(id)?.primaryURL == link("fresh.bin"))

    await h.engine.setReplaceError(.sourceMismatch)
    await #expect(throws: EngineError.sourceMismatch) {
        try await h.queue.updateLink(id, newURL: URL(string: "http://u:p@127.0.0.1:9/f/other")!)
    }
    #expect(try h.secrets.jobSecrets(id).authorization == nil)
}

// MARK: Events

@Test func subscribersGetTheListThenChangesAndAtMostFourSummariesASecond() async throws {
    let h = try await Harness.started()
    let first = await h.add(1)[0]
    await h.expectActive([first])
    await eventually { h.clock.sleeperCount == 1 }
    await h.clock.advance(by: .seconds(1))

    var events = await h.queue.events().makeAsyncIterator()
    guard case .jobChanged(let job) = await events.next(), case .summary(let summary) = await events.next() else {
        Issue.record("Expected the job, then a summary")
        return
    }
    #expect(job.id == first)
    #expect(summary.running == 1)

    for step in 1...20 {
        await h.engine.send(.progress(JobProgress(jobID: first, received: Int64(step), total: 40, bytesPerSecond: 8)), to: first)
    }
    await eventually { await h.job(first)?.receivedBytes == 20 }
    await eventually { h.clock.sleeperCount == 1 }
    await h.clock.advance(by: .milliseconds(250))
    await h.queue.remove([first], partFile: .keep)
    await h.queue.shutDown()

    var summaries: [QueueSummary] = []
    var progress = 0
    var removed: [Job.ID] = []
    while let event = await events.next() {
        switch event {
        case .summary(let summary): summaries.append(summary)
        case .progress: progress += 1
        case .jobRemoved(let id): removed.append(id)
        default: break
        }
    }
    #expect(progress == 20)
    #expect(removed == [first])
    // One at once, one 250 ms later with the latest figures, one for the removal.
    #expect(summaries.count <= 3)
    #expect(summaries.contains { $0.aggregateFraction == 0.5 && $0.totalBytesPerSecond == 8 })
}

@Test func aWrongChecksumIsKeptWithTheJob() async throws {
    let h = try await Harness.started()
    h.post.state.withLock { $0.manual = true }
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.finish(id)
    await eventually { h.post.state.withLock { $0.streams[id] != nil } }
    h.post.send(.failed(JobError(code: "checksumMismatch", message: "Wrong."), actualSHA256: "ab12"), to: id, last: true)
    await eventually { await h.status(id) == .failed }
    #expect(await h.job(id)?.verification == .failed(actual: "ab12"))
}

// MARK: What the engine leaves to the queue

/// The engine reads a stored sidecar when it is given none, so it must be gone before the new start.
@Test func restartDeletesTheSidecarBeforeTheNextStart() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.queue.pause([id])
    try h.resume.save(ResumeState(jobID: id, partPath: "/nowhere/file.macdmpart", total: 100,
                                  segments: [Segment(start: 0, end: 100, cursor: 40)]))
    await h.queue.restart([id])
    await h.expectActive([id])
    #expect(try h.resume.load(id) == nil)
    #expect(await h.engine.resumeStates[id] == .some(nil))
    #expect(await h.job(id)?.receivedBytes == 0)
}

/// A cancelled stream just ends. That is not a failure of the new attempt.
@Test func aCancelledStreamWithoutALastEventChangesNothing() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.queue.restart([id])
    await eventually { await h.engine.startedIDs == [id, id] }
    await settleTasks()
    #expect(await h.status(id) == .running)
    #expect(await h.job(id)?.lastError == nil)
}

/// A server without ranges: nothing can be continued, and the count says so.
@Test func aPausedDownloadThatCannotContinueShowsNoProgress() async throws {
    let h = try await Harness.started()
    let id = await h.add(1)[0]
    await h.expectActive([id])
    await h.engine.send(.progress(JobProgress(jobID: id, received: 60, total: 100)), to: id)
    await eventually { await h.job(id)?.receivedBytes == 60 }
    await h.engine.end(id, with: .paused(ResumeState(jobID: id, partPath: "/nowhere/f.macdmpart", total: 100,
                                                     segments: [Segment(start: 0, end: 100)])))
    await eventually { await h.status(id) == .paused }
    #expect(await h.job(id)?.receivedBytes == 0)
    #expect(await h.job(id)?.totalBytes == 100)
}

// MARK: Folders

@Test func anEmptyPartFileIsNotLeftInTheOldFolder() async throws {
    let directory = try TemporaryDirectory()
    let part = directory.url.appending(path: "a.bin.macdmpart").path(percentEncoded: false)
    for (cursor, stays) in [(Int64(0), false), (40, true)] {
        let h = try await Harness.started()
        let id = await h.add(1)[0]
        await h.expectActive([id])
        await h.queue.pause([id])
        FileManager.default.createFile(atPath: part, contents: Data())
        try h.resume.save(ResumeState(jobID: id, partPath: part, total: 100, segments: [Segment(start: 0, end: 100, cursor: cursor)]))
        await h.queue.update(id, .destinationDirectory("/nowhere/else"))
        await h.queue.resume([id])
        await h.expectActive([id])
        #expect(FileManager.default.fileExists(atPath: part) == stays)
        #expect((try h.resume.load(id) != nil) == stays)
        #expect(await h.job(id)?.destinationDirectory == "/nowhere/else")
    }
}

@Test func onlyDefaultAndImportedFoldersAreCreated() async throws {
    let directory = try TemporaryDirectory()
    func folder(_ name: String) -> String { directory.url.appending(path: name).path(percentEncoded: false) }
    let h = try await Harness.started { $0.downloadDirectory = folder("default/deep") }
    _ = await h.queue.add([JobDraft(url: link("a"), origin: .manual)])
    _ = await h.queue.add([JobDraft(url: link("b"), origin: .manual, destinationDirectory: folder("chosen"))])
    await h.queue.insert([Job(name: "c", sources: [Source(url: link("c"))], destinationDirectory: folder("imported"),
                              status: .queued, origin: .hyperDM(adopted: false))])
    await eventually { await h.engine.startedIDs.count == 3 }
    #expect(FileManager.default.fileExists(atPath: folder("default/deep")))
    #expect(FileManager.default.fileExists(atPath: folder("imported")))
    #expect(!FileManager.default.fileExists(atPath: folder("chosen")))
}

// MARK: Handed over by a browser and taken back

@Test func aJobWithNothingReceivedCanBeWithdrawn() async throws {
    let h = try await Harness.started()
    let ids = await h.add(3)
    await h.expectActive(ids)
    #expect(await h.queue.withdraw(ids[0]))
    #expect(await h.job(ids[0]) == nil)
    #expect(await h.engine.cancelled.map(\.id) == [ids[0]])
    #expect(await h.queue.withdraw(ids[0]), "already gone")

    await h.engine.send(.progress(progress(ids[1], received: 1)), to: ids[1])
    await eventually { await h.job(ids[1])?.receivedBytes == 1 }
    #expect(await !h.queue.withdraw(ids[1]))
    await h.engine.finish(ids[2])
    await eventually { await h.status(ids[2]) == .completed }
    #expect(await !h.queue.withdraw(ids[2]))
    #expect(await h.queue.allJobs().count == 2)
}

private func progress(_ id: Job.ID, received: Int64) -> JobProgress {
    JobProgress(jobID: id, received: received, total: 100, bytesPerSecond: 1, eta: nil, connectionsActive: 1,
                connectionsTarget: 1, resumable: true, segments: [], sources: [])
}

@Test func theNameFollowsTheContainerThatWasWritten() async throws {
    let h = try await Harness.started(streamingVideo: true)
    let id = await h.queue.add([draft("show.m3u8")])[0]
    await eventually { h.media.state.withLock { !$0.started.isEmpty } }
    #expect(await h.job(id)?.name == "show.mp4")
    h.media.send(.finished(FinishedDownload(jobID: id, partPath: "/nowhere/show.mp4.macdmpart.mkv", bytes: 9)), to: id)
    h.media.end(id)
    await eventually { await h.status(id) == .completed }
    #expect(await h.job(id)?.name == "show.mkv")
}

@Test func withStreamingOffStreamLinksAreRefused() async throws {
    let h = try await Harness.started(streamingVideo: false)
    var typed = draft("list")
    typed.mimeType = "application/dash+xml; charset=utf-8"
    var named = draft("a.bin")
    named.kind = .hls
    for outcome in await h.queue.submit([draft("show.m3u8"), draft("show.MPD"), typed, named]) {
        guard case .rejected(let error) = outcome else { Issue.record("\(outcome)"); continue }
        #expect(error.code == "streamingUnavailable" && error.message == "Streaming video is not available in this version.")
    }
    #expect(await h.queue.allJobs().isEmpty)
}

@Test func withStreamingOffLoadedStreamJobsFail() async throws {
    let link = URL(string: "https://files.example.com/show.m3u8")!
    let saved = [JobStatus.queued, .running, .paused, .completed].map {
        Job(kind: $0 == .paused ? .dash : .hls, name: "show.mp4", sources: [Source(url: link)],
            destinationDirectory: "/nowhere", status: $0)
    }
    let h = try await Harness.started(jobs: saved, streamingVideo: false)
    for job in saved.dropLast() {
        #expect(await h.status(job.id) == .failed)
        #expect(await h.job(job.id)?.lastError?.code == "streamingUnavailable")
    }
    #expect(await h.status(saved[3].id) == .completed)
    // Retry fails again, without reaching a downloader.
    await h.queue.resume([saved[0].id])
    await eventually { await h.status(saved[0].id) == .failed }
    #expect(h.media.state.withLock { $0.started.isEmpty })
    #expect(await h.engine.startedIDs.isEmpty)
}
