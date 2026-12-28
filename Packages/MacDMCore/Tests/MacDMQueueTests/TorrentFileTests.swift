import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

@testable import MacDMQueue

// What the queue does around moves, renames and deletions of torrents (spec/13 section 20.12). The files
// themselves are the client's business: `StorageTests` in MacDMTorrentTests.

private func moved(_ job: Job, _ path: String) -> TorrentState {
    var state = job.torrent!
    state.path = path
    return state
}

private func completed(_ number: Int = 1) -> Job {
    Job(kind: .torrent, name: "t", sources: [Source(url: URL(filePath: "/nowhere/t.torrent"))], destinationDirectory: Rig.folder,
        finalPath: Rig.folder + "/t", status: .completed, queueIndex: number, torrent: torrent(number))
}

@Test func T60_aDownloadStopsForAMoveAndKeepsItsPlace() async throws {
    let h = try await Rig { $0.torrentMaxActiveDownloads = 1 }
    let first = await h.addTorrent(1), second = await h.addTorrent(2)
    await h.expectTorrents([first])
    let gate = AsyncStream<Void>.makeStream()
    h.torrents.state.withLock {
        $0.fileWork = { _, job, progress in
            progress(0.5)
            for await _ in gate.stream { break }
            try Task.checkCancellation()
            return moved(job, "/other/t.macdmpart")
        }
    }
    let move = Task { try await h.queue.moveTorrent(first, to: "/other") }
    await eventually { await h.activity(first)?.phase == .moving(0.5) }
    #expect(await h.status(first) == .queued && h.torrents.active.isEmpty)
    // Only one thing at a time.
    await #expect(throws: TorrentFilesError.notAvailable) { try await h.queue.moveTorrent(first, to: "/third") }
    #expect(await h.status(second) == .queued)
    gate.continuation.yield()
    try await move.value
    await h.expectTorrents([first])
    #expect(await h.job(first)?.destinationDirectory == "/other")
    #expect(h.torrents.state.withLock { $0.started.last?.destinationDirectory } == "/other")

    // Cancelled: it goes on where it was.
    let again = Task { try await h.queue.moveTorrent(first, to: "/third") }
    await eventually { await h.activity(first)?.phase == .moving(0.5) }
    async let cancelled: Void = h.queue.cancelTorrentMove(first)
    await settleTasks()
    gate.continuation.yield()
    await cancelled
    await #expect(throws: TorrentFilesError.cancelled) { try await again.value }
    #expect(await h.job(first)?.destinationDirectory == "/other")
    await h.expectTorrents([first])
}

@Test func T61_aSeedIsMovedAndRenamedWithoutStopping() async throws {
    let job = completed()
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    h.torrents.state.withLock {
        $0.fileWork = { what, job, _ in
            switch what {
            case "move /other -": return moved(job, "/other/t")
            case "move /other New name": return moved(job, "/other/New name")
            case "rename 1 c.mp4":
                var state = job.torrent!
                state.files[1].path = ["c.mp4"]
                return state
            default: throw TorrentFilesError.nameTaken("x")
            }
        }
    }
    try await h.queue.moveTorrent(job.id, to: "/other")
    #expect(await h.job(job.id)?.finalPath == "/other/t")
    try await h.queue.renameTorrent(job.id, to: "New name")
    #expect(await h.job(job.id)?.finalPath == "/other/New name")
    #expect(await h.job(job.id)?.name == "New name")
    try await h.queue.renameTorrentFile(job.id, 1, to: "c.mp4")
    #expect(await h.job(job.id)?.torrent?.files[1].path == ["c.mp4"])
    let before = await h.job(job.id)
    await #expect(throws: TorrentFilesError.nameTaken("x")) { try await h.queue.renameTorrentFile(job.id, 0, to: "x") }
    await #expect(throws: TorrentFilesError.invalidName) { try await h.queue.renameTorrentFile(job.id, 0, to: "  ") }
    #expect(await h.job(job.id) == before)
    #expect(h.torrents.starts(job.id) == 1 && h.torrents.active == [job.id])
}

@Test func T62_damagedPiecesOfACompletedTorrentAreDownloadedAgain() async throws {
    let job = completed()
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    h.torrents.state.withLock { $0.fileWork = { _, job, _ in moved(job, Rig.folder + "/t.macdmpart") } }
    var state = try #require(job.torrent)
    state.seeding = .stopped(.damaged)
    h.torrents.send(.metadata(state), to: job.id)
    h.torrents.end(job.id)
    await h.expectStatus(job.id, .running)
    let now = try #require(await h.job(job.id))
    #expect(now.finalPath == nil && now.name == "t" && now.explicitName && now.destinationDirectory == Rig.folder)
    #expect(h.torrents.state.withLock { $0.started.last?.status } == .running)
}

@Test func damagedFilesOfAnotherAppAreRepairedOnlyWhenAskedFor() async throws {
    var job = completed()
    job.origin = .otherApp(name: "Transmission")
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    h.torrents.state.withLock { $0.fileWork = { _, job, _ in moved(job, Rig.folder + "/t.macdmpart") } }
    var state = try #require(job.torrent)
    state.seeding = .stopped(.damaged)
    h.torrents.send(.metadata(state), to: job.id)
    h.torrents.end(job.id)
    await eventually { await h.job(job.id)?.warnings.isEmpty == false }
    await settleTasks()
    let now = try #require(await h.job(job.id))
    #expect(now.status == .completed && now.finalPath == job.finalPath && now.torrent?.seeding == .stopped(.damaged))
    await h.queue.downloadTorrentAgain(job.id)
    await h.expectStatus(job.id, .running)
}

@Test func damagedFilesThatMacDMMadeOfAnotherAppsTorrentAreRepaired() async throws {
    var job = completed()
    job.origin = .otherApp(name: "Transmission", ownsFiles: true)
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    h.torrents.state.withLock { $0.fileWork = { _, job, _ in moved(job, Rig.folder + "/t.macdmpart") } }
    var state = try #require(job.torrent)
    state.seeding = .stopped(.damaged)
    h.torrents.send(.metadata(state), to: job.id)
    h.torrents.end(job.id)
    await h.expectStatus(job.id, .running)
    let now = try #require(await h.job(job.id))
    #expect(now.finalPath == nil && now.warnings.isEmpty && now.origin == job.origin)
}

@Test func T63_locatedFilesAreUsedAgain() async throws {
    var job = completed()
    job.torrent?.seeding = .stopped(.filesMissing)
    let h = try await Rig(jobs: [job])
    await settleTasks()
    #expect(h.torrents.active.isEmpty)
    h.torrents.state.withLock {
        $0.fileWork = { what, job, _ in
            guard what == "locate /found/t" else { throw TorrentFilesError.filesMissing }
            return moved(job, "/found/t")
        }
    }
    await #expect(throws: TorrentFilesError.filesMissing) { try await h.queue.locateTorrent(job.id, at: URL(filePath: "/wrong", directoryHint: .notDirectory)) }
    #expect(h.torrents.active.isEmpty)
    try await h.queue.locateTorrent(job.id, at: URL(filePath: "/found/t", directoryHint: .notDirectory))
    await h.expectTorrents([job.id])
    #expect(await h.job(job.id)?.finalPath == "/found/t")
}

@Test func filesOfACompletedTorrentCanBeChosenAnew() async throws {
    var job = completed()
    job.torrent?.files[1].wanted = false
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    h.torrents.state.withLock {
        $0.fileWork = { what, job, _ in
            var state = moved(job, Rig.folder + "/t.macdmpart")
            #expect(what == "reopen [true, true]")
            state.files[1].wanted = true
            return state
        }
    }
    var files = try #require(job.torrent?.files)
    files[1].wanted = true
    await h.queue.update(job.id, .torrentFiles(files))
    await h.expectStatus(job.id, .running)
    #expect(await h.job(job.id)?.totalBytes == 100)
    try await h.complete(job.id)
    // Fewer: they stay where they are.
    files[0].wanted = false
    await h.queue.update(job.id, .torrentFiles(files))
    #expect(await h.status(job.id) == .completed)
    #expect(await h.job(job.id)?.torrent?.files.map(\.wanted) == [false, true])
    await h.expectTorrents([job.id])
}

@Test func deletedDataGoesToTheTrash() async throws {
    let job = completed()
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    // It cannot be moved there: the torrent stays, and seeds again.
    h.trash.isFull.withLock { $0 = true }
    #expect(await h.queue.removeWithData([job.id]) == [job.id])
    #expect(await h.job(job.id) != nil)
    await h.expectTorrents([job.id])
    h.trash.isFull.withLock { $0 = false }
    let part = await h.addTorrent(2)
    await h.expectTorrents([job.id, part])
    #expect(await h.queue.removeWithData([job.id, part]).isEmpty)
    #expect(h.trash.items.withLock { $0 } == [Rig.folder + "/t", "/nowhere/part"])
    #expect(await h.queue.allJobs().isEmpty && h.torrents.active.isEmpty)
}

@Test func T64_aCreatedTorrentIsWrittenAndSeeded() async throws {
    let folder = try TemporaryDirectory()
    let h = try await Rig { $0.torrentSeedPolicy = .stopWhenComplete }
    let data = Data("made".utf8)
    var state = torrent(5)
    state.files[0].path = [".hidden"]
    h.torrents.state.withLock {
        $0.created = CreatedTorrent(name: "t5", data: data, state: state, magnet: "magnet:?xt=urn:btih:\(hash(5))")
        $0.previews["made"] = TorrentPreview(name: "t5", sourceURL: URL(filePath: "/nowhere/5.torrent"), totalBytes: 100, state: torrent(5))
    }
    let output = folder.url.appending(path: "t5.torrent")
    let recipe = TorrentRecipe(source: URL(filePath: "/nowhere/files/t5", directoryHint: .isDirectory))
    let quiet = try await h.queue.createTorrent(recipe, output: output, startSeeding: false)
    #expect(quiet.job == nil && (try? Data(contentsOf: output)) == data)
    #expect(await h.queue.allJobs().isEmpty)
    let made = try await h.queue.createTorrent(recipe, output: output)
    let id = try #require(made.job)
    await h.expectTorrents([id])
    let job = try #require(await h.job(id))
    #expect(job.finalPath == "/nowhere/files/t5" && job.status == .completed && job.torrent?.seedPolicy == .forever)
    #expect(job.torrent?.options.skipsCheck == true && job.torrent?.files[0].path == [".hidden"])
    // The check is skipped once.
    h.torrents.send(.metadata(try #require(job.torrent)), to: id)
    await eventually { await h.job(id)?.torrent?.options.skipsCheck == false }
    // Again: the same job.
    #expect(try await h.queue.createTorrent(recipe, output: output).job == id)
    await #expect(throws: TorrentCreationError.cannotWrite) {
        try await h.queue.createTorrent(recipe, output: folder.url.appending(path: "none/t5.torrent"))
    }
}

// MARK: A seed that is only about to begin

/// The client had not even been asked to seed yet: it changed files and records next to the start.
@Test func commandsWaitUntilTheClientHasTheSeed() async throws {
    let job = completed()
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    let gate = AsyncStream<Void>.makeStream()
    h.torrents.state.withLock {
        $0.pausing = Task { for await _ in gate.stream { break } }
        $0.fileWork = { [torrents = h.torrents] _, job, _ in
            guard torrents.active.contains(job.id) else { throw TorrentFilesError.notAvailable }
            return moved(job, job.finalPath ?? "")
        }
    }
    await h.queue.setSeeding([job.id], active: false)
    await h.queue.setSeeding([job.id], active: true)
    #expect(await h.activity(job.id)?.phase == .seeding)
    // The fake still has the old one.
    h.torrents.end(job.id)
    let check = Task { await h.queue.recheck([job.id]) }
    // A check that comes after the rename has begun is passed over.
    await settleTasks()
    let rename = Task { try await h.queue.renameTorrentFile(job.id, 0, to: "new.bin") }
    await settleTasks()
    #expect(h.torrents.state.withLock { $0.rechecked.isEmpty })
    gate.continuation.yield()
    try await rename.value
    await check.value
    #expect(h.torrents.state.withLock { $0.rechecked } == [job.id])
    await h.expectTorrents([job.id])
}

/// A report from before the owner turned super-seeding on turned it off, while the client had it on.
@Test func anOldReportDoesNotUndoSuperSeeding() async throws {
    let job = completed()
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    let before = try #require(await h.job(job.id)?.torrent)
    var options = before.options
    options.superSeeding = true
    await h.queue.update(job.id, .torrentOptions(options))
    await eventually { h.torrents.state.withLock { $0.options.last?.1 } == options }
    h.torrents.send(.metadata(before), to: job.id)
    // The client says what it has now whenever it has changed.
    var now = before
    now.options = options
    now.uploadedBytes = 77
    h.torrents.send(.metadata(now), to: job.id)
    await eventually { await h.job(job.id)?.torrent?.uploadedBytes == 77 }
    #expect(await h.job(job.id)?.torrent?.options.superSeeding == true)

    // Nor does the last report of a seed that was stopped before.
    options.superSeeding = false
    await h.queue.update(job.id, .torrentOptions(options))
    await h.queue.setSeeding([job.id], active: false)
    #expect(await h.job(job.id)?.torrent?.options.superSeeding == false)
}

@Test func filesAreLocatedAsSoonAsTheyAreMissed() async throws {
    let job = completed()
    let h = try await Rig(jobs: [job])
    await h.expectTorrents([job.id])
    h.torrents.state.withLock { $0.fileWork = { _, job, _ in moved(job, "/found/t") } }
    var state = try #require(job.torrent)
    state.seeding = .stopped(.filesMissing)
    h.torrents.send(.metadata(state), to: job.id)
    await eventually { await h.job(job.id)?.torrent?.seeding == .stopped(.filesMissing) }
    // The client is still saying goodbye.
    let locate = Task { try await h.queue.locateTorrent(job.id, at: URL(filePath: "/found/t", directoryHint: .notDirectory)) }
    await settleTasks()
    h.torrents.end(job.id)
    try await locate.value
    await eventually { h.torrents.starts(job.id) == 2 }
    #expect(await h.job(job.id)?.finalPath == "/found/t")
}

/// Moved, and stopped before the job was saved: also a torrent that is not started shows where it is.
@Test func aMoveThatACrashInterruptedIsKnownAtLaunch() async throws {
    var seed = completed()
    seed.torrent?.seeding = .stopped(.policyMet)
    var partial = Job(kind: .torrent, name: "p", sources: [Source(url: URL(filePath: "/nowhere/p.torrent"))], destinationDirectory: Rig.folder, queueIndex: 2, torrent: torrent(2))
    partial.status = .paused
    let h = try await Rig(jobs: [seed, partial], places: [seed.id: "/other/t", partial.id: "/other/p.macdmpart"])
    let known = try #require(await h.job(seed.id))
    #expect(known.finalPath == "/other/t" && known.destinationDirectory == "/other")
    #expect(await h.job(partial.id)?.destinationDirectory == "/other")
    await eventually { await h.jobs.jobs.first { $0.id == seed.id }?.finalPath == "/other/t" }
}
