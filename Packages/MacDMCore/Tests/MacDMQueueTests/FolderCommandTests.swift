import Foundation
import MacDMModels
import Testing

@testable import MacDMQueue

/// A folder of its own in the temporary folder, with what the tests put into it.
private struct Place {
    let root: String

    init() throws {
        root = FolderPath.clean(FileManager.default.temporaryDirectory.appending(path: "macdm-folders-\(UUID().uuidString)").path(percentEncoded: false))
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { root + "/" + name }

    @discardableResult
    func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: path(name), withIntermediateDirectories: true)
        return path(name)
    }

    @discardableResult
    func file(_ name: String, _ text: String = "content") throws -> String {
        try Data(text.utf8).write(to: URL(filePath: path(name)))
        return path(name)
    }

    func text(_ name: String) -> String? { (try? Data(contentsOf: URL(filePath: path(name)))).map { String(decoding: $0, as: UTF8.self) } }
    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: path(name)) }
    func remove() { try? FileManager.default.removeItem(atPath: root) }
}

private func finished(_ path: String, number: Int = 1) -> Job {
    Job(kind: .http, name: (path as NSString).lastPathComponent, sources: [Source(url: link("f\(number).bin"))],
        destinationDirectory: (path as NSString).deletingLastPathComponent, finalPath: path, status: .completed, queueIndex: number)
}

@Test func aFinishedFileIsRenamedOnDiskAndNothingIsReplaced() async throws {
    let place = try Place()
    defer { place.remove() }
    let job = finished(try place.file("a.zip", "mine"))
    try place.file("taken.zip", "other")
    let rig = try await Rig(jobs: [job])

    try await rig.queue.rename(job.id, to: "b.zip")
    var now = try #require(await rig.job(job.id))
    #expect(now.name == "b.zip" && now.finalPath == place.path("b.zip") && now.explicitName)
    #expect(place.text("b.zip") == "mine" && !place.has("a.zip"))

    await #expect(throws: TorrentFilesError.nameTaken("taken.zip")) { try await rig.queue.rename(job.id, to: "taken.zip") }
    await #expect(throws: TorrentFilesError.invalidName) { try await rig.queue.rename(job.id, to: "x/y.zip") }
    await #expect(throws: TorrentFilesError.invalidName) { try await rig.queue.rename(job.id, to: "  ") }
    now = try #require(await rig.job(job.id))
    #expect(now.finalPath == place.path("b.zip"))
    #expect(place.text("taken.zip") == "other" && place.text("b.zip") == "mine")

    // Only the case of a letter: the file is not in its own way.
    try await rig.queue.rename(job.id, to: "B.zip")
    #expect(await rig.job(job.id)?.finalPath == place.path("B.zip"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: place.root).sorted() == ["B.zip", "taken.zip"])

    try FileManager.default.removeItem(atPath: place.path("B.zip"))
    await #expect(throws: TorrentFilesError.fileMissing("B.zip")) { try await rig.queue.rename(job.id, to: "c.zip") }
    #expect(await rig.job(job.id)?.name == "B.zip")
}

@Test func aDownloadThatIsNotFinishedOnlyChangesItsName() async throws {
    let rig = try await Rig()
    let id = await rig.add()[0]
    await rig.expectActive([id])
    try await rig.queue.rename(id, to: "other.bin")
    let job = try #require(await rig.job(id))
    #expect(job.name == "other.bin" && job.explicitName && job.status == .running)
}

@Test func aFinishedFileMovesIntoAnotherFolder() async throws {
    let place = try Place()
    defer { place.remove() }
    let job = finished(try place.file("a.zip", "mine"))
    try place.folder("games")
    try place.folder("full")
    try place.file("full/a.zip", "other")
    let rig = try await Rig(jobs: [job])

    await #expect(throws: TorrentFilesError.folderMissing(place.path("nowhere"))) { try await rig.queue.relocate(job.id, to: place.path("nowhere")) }
    await #expect(throws: TorrentFilesError.nameTaken("a.zip")) { try await rig.queue.relocate(job.id, to: place.path("full")) }
    #expect(place.text("a.zip") == "mine" && place.text("full/a.zip") == "other")
    #expect(await rig.job(job.id)?.finalPath == place.path("a.zip"))

    try await rig.queue.relocate(job.id, to: place.path("games") + "/")
    let now = try #require(await rig.job(job.id))
    #expect(now.finalPath == place.path("games/a.zip") && now.destinationDirectory == place.path("games"))
    #expect(place.text("games/a.zip") == "mine" && !place.has("a.zip"))
    // Where it is already.
    try await rig.queue.relocate(job.id, to: place.path("games"))
    #expect(place.text("games/a.zip") == "mine")
}

/// To another disk a file is copied. The copy has its name only when it is whole, and then the old file goes.
@Test func aFileThatIsCopiedToItsNewFolderLeavesNothingHalfDone() async throws {
    let place = try Place()
    defer { place.remove() }
    let job = finished(try place.file("a.zip", "mine"))
    try place.folder("games")
    try place.folder("full")
    try place.file("full/a.zip", "other")
    let rig = try await Rig(jobs: [job])

    await #expect(throws: TorrentFilesError.nameTaken("a.zip")) { try await rig.queue.carry(job.id, from: place.path("a.zip"), to: place.path("full/a.zip")) }
    #expect(place.text("a.zip") == "mine" && place.text("full/a.zip") == "other")
    #expect(try FileManager.default.contentsOfDirectory(atPath: place.path("full")) == ["a.zip"])

    try await rig.queue.carry(job.id, from: place.path("a.zip"), to: place.path("games/a.zip"))
    #expect(place.text("games/a.zip") == "mine" && !place.has("a.zip"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: place.path("games")) == ["a.zip"])
}

@Test func aRunningDownloadIsBoundForTheNewFolderAndGoesOn() async throws {
    let place = try Place()
    defer { place.remove() }
    let rig = try await Rig()
    let id = await rig.add()[0]
    await rig.expectActive([id])

    try await rig.queue.relocate(id, to: place.root)
    await eventually { await rig.engine.startedIDs == [id, id] }
    #expect(await rig.engine.started.last?.destinationDirectory == place.root)
    #expect(await rig.engine.paused == [id])
    let job = try #require(await rig.job(id))
    #expect(job.status == .running && job.destinationDirectory == place.root)

    // One that waits only has another destination.
    await rig.queue.pause([id])
    await rig.expectStatus(id, .paused)
    try place.folder("later")
    try await rig.queue.relocate(id, to: place.path("later"))
    #expect(await rig.job(id)?.destinationDirectory == place.path("later"))
    #expect(await rig.engine.startedIDs == [id, id])
}

@Test func renamingAFolderTakesItsDownloadsAlong() async throws {
    let place = try Place()
    defer { place.remove() }
    try place.folder("old/inner")
    var done = finished(try place.file("old/inner/a.zip", "mine"), number: 1)
    done.extraction = ExtractionResult(folder: place.path("old/inner/a"))
    try place.file("old/notes.txt", "not a download")
    let paused = Job(kind: .http, name: "b.bin", sources: [Source(url: link("b.bin"))], destinationDirectory: place.path("old"), status: .paused, queueIndex: 2)
    try place.file("old/b.bin.macdmpart", "half")
    let running = Job(kind: .http, name: "c.bin", sources: [Source(url: link("c.bin"))], destinationDirectory: place.path("old"), status: .queued, queueIndex: 3)
    var seedingState = torrent(1)
    seedingState.seeding = .active(since: Date(timeIntervalSince1970: 0))
    seedingState.path = place.path("old/t")
    let seeding = Job(kind: .torrent, name: "t", sources: [Source(url: URL(filePath: "/nowhere/t.torrent"))], destinationDirectory: place.path("old"),
                      finalPath: place.path("old/t"), status: .completed, queueIndex: 4, torrent: seedingState)
    let elsewhere = finished(try place.file("z.zip"), number: 5)
    var partial = torrent(2)
    partial.path = place.path("old/u.macdmpart")
    let leeching = Job(kind: .torrent, name: "u", sources: [Source(url: URL(filePath: "/nowhere/u.torrent"))], destinationDirectory: place.path("old"),
                       status: .queued, queueIndex: 6, torrent: partial)
    try place.file("old/u.macdmpart", "pieces")
    let rig = try await Rig(jobs: [done, paused, running, seeding, elsewhere, leeching])
    try rig.resume.save(ResumeState(jobID: paused.id, partPath: place.path("old/b.bin.macdmpart"), total: 100,
                                    segments: [Segment(start: 0, end: 100, cursor: 40)]))
    await rig.expectActive([running.id])
    await eventually { rig.torrents.active == [seeding.id, leeching.id] }
    // The engine records how far a download came when it stops, which is after the folder was asked about.
    await rig.engine.setPart(place.path("old/c.bin.macdmpart"), store: rig.resume)
    try place.file("old/c.bin.macdmpart", "some")

    let new = try await rig.queue.renameFolder(place.path("old"), to: "new")
    #expect(new == place.path("new"))
    #expect(!place.has("old") && place.text("new/inner/a.zip") == "mine" && place.text("new/notes.txt") == "not a download")
    #expect(place.text("new/b.bin.macdmpart") == "half")

    let first = try #require(await rig.job(done.id))
    #expect(first.finalPath == place.path("new/inner/a.zip") && first.destinationDirectory == place.path("new/inner"))
    #expect(first.extraction?.folder == place.path("new/inner/a"))
    #expect(await rig.job(paused.id)?.destinationDirectory == place.path("new"))
    #expect(try rig.resume.load(paused.id)?.partPath == place.path("new/b.bin.macdmpart"))
    #expect(await rig.job(paused.id)?.status == .paused)
    #expect(await rig.job(elsewhere.id) == elsewhere)

    // What was running stopped for the moment and goes on in the folder as it is called now.
    await eventually { await rig.engine.startedIDs == [running.id, running.id] }
    #expect(await rig.engine.started.last?.destinationDirectory == place.path("new"))
    #expect(await rig.engine.paused == [running.id])
    await rig.expectStatus(running.id, .running)
    #expect(try rig.resume.load(running.id)?.partPath == place.path("new/c.bin.macdmpart"))
    #expect(await rig.engine.resumeStates[running.id]??.partPath == place.path("new/c.bin.macdmpart"))
    #expect(place.text("new/c.bin.macdmpart") == "some" && place.text("new/u.macdmpart") == "pieces")
    await eventually { rig.torrents.starts(seeding.id) == 2 && rig.torrents.starts(leeching.id) == 2 }
    let downloading = try #require(await rig.job(leeching.id))
    #expect(downloading.status == .running && downloading.torrent?.path == place.path("new/u.macdmpart") && downloading.destinationDirectory == place.path("new"))
    let torrentJob = try #require(await rig.job(seeding.id))
    #expect(torrentJob.finalPath == place.path("new/t") && torrentJob.torrent?.path == place.path("new/t"))
    let told = rig.torrents.state.withLock { $0.renamedFolders }
    #expect(Set(told.map(\.id)) == [seeding.id, leeching.id] && told.allSatisfy { $0.old == place.path("old") && $0.new == place.path("new") })
    // Only once each of them had stopped.
    #expect(rig.torrents.state.withLock { Set($0.paused) } == [seeding.id, leeching.id])
}

/// A file that is being put in its place, checked or extracted is not touched, nor is its folder.
@Test func nothingIsMovedOrRenamedWhileAFileIsBeingFinished() async throws {
    let place = try Place()
    defer { place.remove() }
    try place.folder("old")
    try place.folder("other")
    let job = Job(kind: .http, name: "c.bin", sources: [Source(url: link("c.bin"))], destinationDirectory: place.path("old"), status: .queued)
    let rig = try await Rig(jobs: [job])
    rig.post.state.withLock { $0.manual = true }
    await rig.expectActive([job.id])
    await rig.engine.finish(job.id)
    await rig.expectStatus(job.id, .processing)

    await #expect(throws: TorrentFilesError.notAvailable) { try await rig.queue.renameFolder(place.path("old"), to: "new") }
    await #expect(throws: TorrentFilesError.notAvailable) { try await rig.queue.rename(job.id, to: "d.bin") }
    await #expect(throws: TorrentFilesError.notAvailable) { try await rig.queue.relocate(job.id, to: place.path("other")) }
    #expect(place.has("old") && !place.has("new"))
    let now = try #require(await rig.job(job.id))
    #expect(now.status == .processing && now.name == "c.bin" && now.destinationDirectory == place.path("old"))
}

@Test func aFolderKeepsItsNameWhenTheNewOneIsTakenOrOthersRelyOnIt() async throws {
    let place = try Place()
    defer { place.remove() }
    try place.folder("old")
    try place.folder("taken")
    try place.folder("saved/here")
    let job = finished(try place.file("old/a.zip"))
    let rig = try await Rig(jobs: [job]) { $0.downloadDirectory = place.path("saved/here") }

    await #expect(throws: TorrentFilesError.nameTaken("taken")) { try await rig.queue.renameFolder(place.path("old"), to: "taken") }
    await #expect(throws: TorrentFilesError.invalidName) { try await rig.queue.renameFolder(place.path("old"), to: "a/b") }
    await #expect(throws: TorrentFilesError.invalidName) { try await rig.queue.renameFolder(place.path("old"), to: "..") }
    // New downloads are saved below it.
    await #expect(throws: TorrentFilesError.folderKept("saved")) { try await rig.queue.renameFolder(place.path("saved"), to: "other") }
    await #expect(throws: TorrentFilesError.folderKept("Downloads")) { try await rig.queue.renameFolder(NSHomeDirectory() + "/Downloads", to: "other") }
    #expect(place.has("old/a.zip") && place.has("saved/here"))
    #expect(await rig.job(job.id) == job)
    // The same name: nothing to do.
    #expect(try await rig.queue.renameFolder(place.path("old"), to: "old") == place.path("old"))
}

/// A folder that is not on disk, as before a download has begun there, is only a name in the list.
@Test func aFolderThatIsNotThereYetIsRenamedInTheListOnly() async throws {
    let place = try Place()
    defer { place.remove() }
    let waiting = Job(kind: .http, name: "b.bin", sources: [Source(url: link("b.bin"))], destinationDirectory: place.path("later/sub"), status: .paused)
    let rig = try await Rig(jobs: [waiting])
    #expect(try await rig.queue.renameFolder(place.path("later"), to: "soon") == place.path("soon"))
    #expect(await rig.job(waiting.id)?.destinationDirectory == place.path("soon/sub"))
    #expect(!place.has("soon") && !place.has("later"))
}

@Test func aNewFolderIsMadeOnceUnderAValidName() async throws {
    let place = try Place()
    defer { place.remove() }
    let rig = try await Rig()
    #expect(try rig.queue.createFolder(in: place.root, named: " games ") == place.path("games"))
    var isFolder: ObjCBool = false
    #expect(FileManager.default.fileExists(atPath: place.path("games"), isDirectory: &isFolder) && isFolder.boolValue)
    #expect(throws: TorrentFilesError.nameTaken("games")) { try rig.queue.createFolder(in: place.root, named: "games") }
    #expect(throws: TorrentFilesError.invalidName) { try rig.queue.createFolder(in: place.root, named: "a/b") }
    #expect(throws: TorrentFilesError.invalidName) { try rig.queue.createFolder(in: place.root, named: "") }
}
