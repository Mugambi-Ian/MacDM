import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Moving, renaming, finding and checking the files of a torrent (spec/13 section 20.12).

private let nowhere = [["http://127.0.0.1:9/a"]]

/// A small disk image: another volume. Needs no privileges.
final class TestVolume: Sendable {
    let temporary: TemporaryDirectory
    let mountPoint: URL
    var path: String { mountPoint.path(percentEncoded: false) }

    init(_ system: String = "APFS", megabytes: Int = 64) async throws {
        temporary = try TemporaryDirectory()
        mountPoint = temporary.url.appending(path: "volume", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let image = temporary.url.appending(path: "volume.dmg").path(percentEncoded: false)
        try await Self.hdiutil("create", "-size", "\(megabytes)m", "-fs", system, "-volname", "MACDMTEST", "-quiet", image)
        try await Self.hdiutil("attach", image, "-nobrowse", "-noverify", "-quiet", "-mountpoint", path)
    }

    func detach() async { try? await Self.hdiutil("detach", path, "-force", "-quiet") }

    private static func hdiutil(_ arguments: String...) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard status == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSDebugDescriptionErrorKey: "hdiutil \(arguments[0]) failed"]) }
    }
}

/// Makes one step fail, or tells the test that it was reached.
final class Faults: Sendable {
    private let state = Mutex<(step: TorrentMover.Step?, code: Int32, seen: [TorrentMover.Step])>((nil, EIO, []))
    private let hook = Mutex<(@Sendable (TorrentMover.Step) -> Void)?>(nil)
    func fail(at step: TorrentMover.Step?, _ code: Int32 = EIO) { state.withLock { $0 = (step, code, []) } }
    func onStep(_ body: (@Sendable (TorrentMover.Step) -> Void)?) { hook.withLock { $0 = body } }
    var seen: [TorrentMover.Step] { state.withLock { $0.seen } }
    var check: @Sendable (TorrentMover.Step) throws(StorageError) -> Void {
        { [self] (step) throws(StorageError) in
            hook.withLock { $0 }?(step)
            let code: Int32? = state.withLock {
                $0.seen.append(step)
                return $0.step == step ? $0.code : nil
            }
            if let code { throw StorageError(code: code, path: "fault") }
        }
    }
}

private func names(_ path: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
private func text(_ url: URL) -> String {
    let path = url.path(percentEncoded: false)
    return path.hasSuffix("/") ? String(path.dropLast()) : path
}

private let album = TorrentFixture.multiple("album", [
    .init(["one.bin"], size: 700_001, seed: 1), .init(["disc", "two.bin"], size: 900_003, seed: 2), .init(["empty.txt"], size: 0),
], pieceLength: 65_536, trackers: nowhere)

/// A new client gets the whole torrent from `seeder`.
private func expectLeecherCompletes(_ fixture: TorrentFixture, from seeder: TestClient, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let port = try #require(seeder.client.portStatus.listening)
    let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
    let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
    let finished = try #require(await log.finish(sourceLocation: sourceLocation), sourceLocation: sourceLocation)
    #expect(fixture.matches(URL(filePath: finished.partPath)), sourceLocation: sourceLocation)
    await leecher.client.shutDown()
}

@Suite(.serialized) struct StorageTests {
    @Test(arguments: ["APFS", "ExFAT"]) func T60_setLocationToAnotherVolumeWhileSeeding(system: String) async throws {
        let volume = try await TestVolume(system)
        let faults = Faults()
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] }; $0.moveFault = faults.check }
        var (job, log) = try await seeder.seed(album)
        let old = try #require(job.finalPath)
        // Something of the owner's stays.
        try Data("note".utf8).write(to: URL(filePath: old).appending(path: "note.txt"))

        // A leecher is served all the way through: it is held back until the move has begun.
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let download = EventLog(leecher.client.start(try await leecher.job(album) { $0.speedLimit = 400_000 }, resume: false))
        await eventually { (download.progress.last?.received ?? 0) > 0 }
        let fractions = Mutex<[Double]>([])
        let state = try await seeder.client.moveFiles(job, to: volume.path, name: nil) { value in fractions.withLock { $0.append(value) } }
        let new = volume.path + "/album"
        #expect(state.path == new && album.matches(URL(filePath: new)))
        #expect(names(old) == ["note.txt"])
        #expect(await seeder.client.torrentSnapshot(job.id)?.phase == .seeding && !log.isOver)
        let seen = fractions.withLock { $0 }
        #expect(seen.last == 1 && seen == seen.sorted())
        #expect(faults.seen.contains(.verify(file: 1)))
        let finished = try #require(await download.finish())
        #expect(album.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        try await expectLeecherCompletes(album, from: seeder)
        await seeder.client.shutDown()

        // The job does not know yet, as after a crash: the client finds them, and says so.
        let again = try TestClient(folder: seeder.folder) { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        try FileManager.default.removeItem(atPath: old)
        job.torrent?.seeding = .notStarted
        log = EventLog(again.client.start(job, resume: true))
        await eventually { await again.client.torrentSnapshot(job.id)?.phase == .seeding }
        #expect(log.lastState?.path == new)
        await again.client.shutDown()
        await volume.detach()
    }

    static let copySteps: [TorrentMover.Step] = [.open, .create, .copy(file: 0), .copy(file: 1), .sync(file: 0), .verify(file: 1), .publish, .record]

    @Test func aMoveThatFailsAtAnyStepChangesNothing() async throws {
        let volume = try await TestVolume()
        let faults = Faults()
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] }; $0.moveFault = faults.check }
        let (job, _) = try await seeder.seed(album)
        let old = try #require(job.finalPath)
        let store = TorrentFiles(paths: seeder.folder.paths)
        let hash = InfoHash(v1: Digest20(album.infoHash)!)
        let other = seeder.folder.url.appending(path: "other", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        func expectUnchanged(_ target: String, _ what: String) {
            #expect(album.matches(URL(filePath: old)), "\(what)")
            #expect(names(target).isEmpty, "\(what)")
            let record = store.loadResume(hash)
            #expect(record?.path == old && record?.move == nil, "\(what)")
        }
        // Once while it seeds, once while it does not.
        for isActive in [true, false] {
            if !isActive { await seeder.client.pause(job.id) }
            for (target, steps) in [(volume.path, Self.copySteps), (text(other), [.open, .rename, .record])] {
                for step in steps {
                    faults.fail(at: step, step == .publish ? ENOSPC : EIO)
                    await #expect(throws: TorrentFilesError.self, "\(step)") { try await seeder.client.moveFiles(job, to: target, name: nil) { _ in } }
                    #expect(faults.seen.contains(step))
                    expectUnchanged(target, "\(step), active: \(isActive)")
                    if isActive { #expect(await seeder.client.torrentSnapshot(job.id)?.phase == .seeding) }
                }
            }
            if isActive {
                faults.fail(at: nil)
                try await expectLeecherCompletes(album, from: seeder)
            }
        }
        // Cancelled in the middle.
        faults.fail(at: nil)
        let started = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        faults.onStep { step in
            guard step == .copy(file: 1) else { return }
            started.continuation.yield()
            // On the queue of the mover, which is not one of the cooperative threads.
            _ = gate.wait(timeout: .now() + 60)
        }
        let move = Task { try await seeder.client.moveFiles(job, to: volume.path, name: nil) { _ in } }
        for await _ in started.stream { break }
        move.cancel()
        gate.signal()
        faults.onStep(nil)
        await #expect(throws: TorrentFilesError.cancelled) { try await move.value }
        expectUnchanged(volume.path, "cancelled")

        // Something is there already. It is not touched.
        try FileManager.default.createDirectory(at: other.appending(path: "album"), withIntermediateDirectories: true)
        await #expect(throws: TorrentFilesError.nameTaken("album")) { try await seeder.client.moveFiles(job, to: text(other), name: nil) { _ in } }
        #expect(names(text(other)) == ["album"] && names(text(other) + "/album").isEmpty && album.matches(URL(filePath: old)))

        // After the new place is recorded, a file that cannot be deleted is only a copy too many.
        faults.fail(at: .delete(file: 1))
        #expect(try await seeder.client.moveFiles(job, to: volume.path, name: nil) { _ in }.path == volume.path + "/album")
        #expect(album.matches(URL(filePath: volume.path + "/album")) && album.matches(URL(filePath: old)))
        #expect(store.loadResume(hash)?.path == volume.path + "/album")
        await seeder.client.shutDown()
        await volume.detach()
    }

    /// The app stopped in the middle of a move: what the record says decides, and nothing is lost.
    @Test func aMoveCutShortByACrashIsSettledAtTheNextStart() async throws {
        let folder = try TemporaryDirectory()
        let metainfo = try Metainfo(torrentFile: album.metainfo)
        let a = folder.url.appending(path: "a", directoryHint: .notDirectory), b = folder.url.appending(path: "b", directoryHint: .notDirectory)
        for place in [a, b] { try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true) }
        _ = try album.write(to: a)
        var record = TorrentResume(infoHash: album.infoHashHex, jobID: UUID(), pieces: Data(), path: text(a) + "/album", isComplete: true,
                                   files: metainfo.state().files.map { .init(wanted: $0.wanted, priority: 0, path: $0.path) })
        record.move = .init(from: text(a) + "/album", to: text(b) + "/album")
        // Copied half: the copy goes.
        let half = b.appending(path: "album" + TorrentMover.temporarySuffix)
        try FileManager.default.createDirectory(at: half, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: half.appending(path: "one.bin"))
        #expect(record.settled(metainfo).path == text(a) + "/album" && record.settled(metainfo).move == nil)
        #expect(names(text(b)).isEmpty && album.matches(a.appending(path: "album")))
        // Renamed, but not recorded.
        try FileManager.default.moveItem(at: a.appending(path: "album"), to: b.appending(path: "album"))
        #expect(record.settled(metainfo).path == text(b) + "/album")
    }

    @Test func aPartialDownloadMovesAndGoesOn() async throws {
        let volume = try await TestVolume()
        let fixture = TorrentFixture.single("part.bin", size: 8 * mebibyte, pieceLength: 65_536, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await leecher.job(fixture) { $0.speedLimit = 1 << 20 }
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { (log.progress.last?.received ?? 0) > mebibyte }
        // Only while it is paused.
        await #expect(throws: TorrentFilesError.notAvailable) { try await leecher.client.moveFiles(job, to: volume.path, name: nil) { _ in } }
        await leecher.client.pause(job.id)
        let state = try await leecher.client.moveFiles(job, to: volume.path, name: nil) { _ in }
        #expect(state.path == volume.path + "/part.bin.macdmpart")
        #expect(names(text(leecher.downloads)).isEmpty && names(volume.path) == ["part.bin.macdmpart"])

        job.speedLimit = nil
        // Again as after a crash: the job still names the old folder.
        let second = EventLog(leecher.client.start(job, resume: true))
        let finished = try #require(await second.finish())
        #expect(finished.partPath == volume.path + "/part.bin" && fixture.matches(URL(filePath: finished.partPath)))
        #expect((second.lastState?.downloadedBytes ?? .max) < fixture.totalLength + 2 * mebibyte)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
        await volume.detach()
    }

    @Test func T61_renamedWhileSeeding() async throws {
        let faults = Faults()
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] }; $0.moveFault = faults.check }
        var (job, _) = try await seeder.seed(album)
        let downloads = text(seeder.downloads)
        var state = try await seeder.client.renameFile(job, 1, to: "second.bin")
        #expect(state.files[1].path == ["disc", "second.bin"])
        #expect(names(downloads + "/album/disc") == ["second.bin"])
        // Taken by another file, on disk or in the torrent, or no name at all.
        try Data().write(to: URL(filePath: downloads + "/album/mine.txt"))
        await #expect(throws: TorrentFilesError.nameTaken("mine.txt")) { try await seeder.client.renameFile(job, 0, to: "mine.txt") }
        await #expect(throws: TorrentFilesError.nameTaken("EMPTY.txt")) { try await seeder.client.renameFile(job, 0, to: "EMPTY.txt") }
        await #expect(throws: TorrentFilesError.nameTaken("disc")) { try await seeder.client.renameFile(job, 0, to: "disc") }
        for name in ["", ".", "..", "a/b"] { await #expect(throws: TorrentFilesError.invalidName) { try await seeder.client.renameFile(job, 0, to: name) } }
        faults.fail(at: .rename)
        await #expect(throws: TorrentFilesError.self) { try await seeder.client.renameFile(job, 0, to: "x") }
        faults.fail(at: nil)
        #expect(names(downloads + "/album") == ["disc", "empty.txt", "mine.txt", "one.bin"])
        // Only the case.
        state = try await seeder.client.renameFile(job, 0, to: "One.bin")
        #expect(names(downloads + "/album").contains("One.bin"))
        state = try await seeder.client.moveFiles(job, to: downloads, name: "Best of") { _ in }
        #expect(state.path == downloads + "/Best of" && names(downloads) == ["Best of"])
        #expect(await seeder.client.torrentSnapshot(job.id)?.phase == .seeding)
        try await expectLeecherCompletes(album, from: seeder)

        // Not active: the same, and the next start knows.
        await seeder.client.pause(job.id)
        job.finalPath = state.path
        job.torrent = state
        job.torrent?.seeding = .notStarted
        state = try await seeder.client.renameFile(job, 2, to: "nothing.txt")
        #expect(names(downloads + "/Best of") == ["One.bin", "disc", "mine.txt", "nothing.txt"])
        _ = seeder.client.start(job, resume: true)
        await eventually { await seeder.client.torrentSnapshot(job.id)?.phase == .seeding }
        try await expectLeecherCompletes(album, from: seeder)
        await seeder.client.shutDown()
    }

    @Test func T61_aFileIsRenamedWhileItDownloads() async throws {
        let seeder = try TestClient()
        try await seeder.seed(album)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { $0.torrentPartSuffix = true } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await leecher.job(album) { $0.speedLimit = 300_000 }
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { (log.progress.last?.received ?? 0) > 100_000 }
        let state = try await leecher.client.renameFile(job, 1, to: "zwei.bin")
        #expect(state.files[1].path == ["disc", "zwei.bin"])
        await leecher.client.setLimits(global: nil, perJob: [:])
        let finished = try #require(await log.finish())
        #expect(names(finished.partPath + "/disc") == ["zwei.bin"] && names(finished.partPath) == ["disc", "empty.txt", "one.bin"])
        #expect(TorrentFixture.sha256(of: URL(filePath: finished.partPath + "/disc/zwei.bin")) == album.files[1].content.sha256)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T62_aWrongByteIsFoundAndDownloadedAgain() async throws {
        let seeder = try TestClient()
        try await seeder.seed(album)
        let port = try #require(seeder.client.portStatus.listening)
        let other = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var (job, log) = try await other.seed(album)
        let path = try #require(job.finalPath)
        // Whole: the check changes nothing.
        await other.client.recheck(job.id)
        await eventually { TorrentFiles(paths: other.folder.paths).loadResume(InfoHash(v1: Digest20(album.infoHash)!))?.needsCheck == false }
        await eventually { await other.client.torrentSnapshot(job.id)?.phase == .seeding }

        let file = try FileHandle(forUpdating: URL(filePath: path + "/one.bin"))
        try file.seek(toOffset: 200_000)
        let byte = try #require(try file.read(upToCount: 1)?.first)
        try file.seek(toOffset: 200_000)
        try file.write(contentsOf: Data([byte ^ 1]))
        try file.close()
        await other.client.recheck(job.id)
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.damaged))
        // What the queue does then.
        let state = try await other.client.reopen(job, files: try #require(job.torrent?.files))
        #expect(state.path == path + ".macdmpart")
        job.status = .running
        job.finalPath = nil
        job.torrent = state
        job.torrent?.seeding = .notStarted
        log = EventLog(other.client.start(job, resume: true))
        let finished = try #require(await log.finish())
        #expect(finished.partPath == path && album.matches(URL(filePath: path)))
        // That piece, and no other.
        #expect(log.lastState?.downloadedBytes == 65_536)
        await other.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func aCancelledCheckKeepsWhatWasKnown() async throws {
        let fixture = TorrentFixture.single("check.bin", size: 32 * mebibyte, pieceLength: 65_536, trackers: nowhere)
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let (job, log) = try await seeder.seed(fixture)
        let session = try #require(seeder.client.session(job.id))
        await session.cancelDuringCheck()
        #expect(await seeder.client.torrentSnapshot(job.id)?.phase == .seeding && !log.isOver)
        #expect(await session.content?.picker.isComplete == true)
        #expect(TorrentFiles(paths: seeder.folder.paths).loadResume(InfoHash(v1: Digest20(fixture.infoHash)!))?.needsCheck == false)
        try await expectLeecherCompletes(fixture, from: seeder)
        await seeder.client.shutDown()
    }

    @Test func T63_missingFilesAreFoundAtTheStartAndLocated() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        var job = try await client.seedJob(album)
        let path = try #require(job.finalPath)
        let elsewhere = client.folder.url.appending(path: "elsewhere", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: path, toPath: text(elsewhere) + "/renamed")
        var log = EventLog(client.client.start(job, resume: true))
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.filesMissing))
        // Nothing was made up in its place.
        #expect(!FileManager.default.fileExists(atPath: path))
        await #expect(throws: TorrentFilesError.filesMissing) { try await client.client.locateFiles(job, at: text(client.downloads)) }
        let state = try await client.client.locateFiles(job, at: text(elsewhere) + "/renamed")
        #expect(state.path == text(elsewhere) + "/renamed")
        job.finalPath = state.path
        log = EventLog(client.client.start(job, resume: true))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        try await expectLeecherCompletes(album, from: client)
        await client.client.shutDown()
    }

    /// The folder a torrent is in gets another name in MacDM: its record follows, and nothing is checked again.
    @Test func aTorrentFollowsItsRenamedFolder() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        var job = try await client.seedJob(album)
        var log = EventLog(client.client.start(job, resume: true))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        await client.client.pause(job.id)
        await eventually { log.isOver }
        let files = TorrentFiles(paths: client.folder.paths), state = try #require(job.torrent)
        let hash = try #require(InfoHash(state))
        let before = try #require(files.loadResume(hash))
        let path = try #require(job.finalPath), old = (path as NSString).deletingLastPathComponent
        let new = (old as NSString).deletingLastPathComponent + "/renamed"
        #expect(before.path == path)

        try FileManager.default.moveItem(atPath: old, toPath: new)
        let moved = try #require(FolderPath.moved(path, from: old, to: new))
        job.finalPath = moved
        job.destinationDirectory = new
        job.torrent?.path = moved
        await client.client.folderRenamed(job, from: old, to: new)
        let after = try #require(files.loadResume(hash))
        #expect(after.path == moved && after.pieces == before.pieces && after.needsCheck == before.needsCheck && after.isComplete)
        // A torrent that is somewhere else is left alone.
        await client.client.folderRenamed(job, from: "/somewhere/else", to: "/another")
        #expect(files.loadResume(hash) == after)

        log = EventLog(client.client.start(job, resume: true))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        #expect(!FileManager.default.fileExists(atPath: path))
        try await expectLeecherCompletes(album, from: client)
        await client.client.shutDown()
    }

    @Test func T63_aPartialDownloadThatIsGoneIsNotBegunAgain() async throws {
        let fixture = TorrentFixture.single("gone.bin", size: 4 * mebibyte, pieceLength: 65_536, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await leecher.job(fixture) { $0.speedLimit = 1 << 20 }
        var log = EventLog(leecher.client.start(job, resume: false))
        await eventually { (log.progress.last?.received ?? 0) > 500_000 }
        await leecher.client.pause(job.id)
        let part = text(leecher.downloads) + "/gone.bin.macdmpart"
        let elsewhere = leecher.folder.url.appending(path: "elsewhere", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: part, toPath: text(elsewhere) + "/gone.bin.macdmpart")
        log = EventLog(leecher.client.start(job, resume: true))
        await eventually { log.isOver }
        #expect(log.failure == .filesMissing && names(text(leecher.downloads)).isEmpty)
        // The folder is enough.
        let state = try await leecher.client.locateFiles(job, at: text(elsewhere))
        #expect(state.path == text(elsewhere) + "/gone.bin.macdmpart")
        job.destinationDirectory = text(elsewhere)
        job.speedLimit = nil
        log = EventLog(leecher.client.start(job, resume: true))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    /// Pieces that reach into a file nobody wanted go with its pad. The rest is seeded all the same.
    @Test func filesAreAddedToACompletedTorrent() async throws {
        let fixture = TorrentFixture.multiple("set", [.init(["a"], size: 300_001, seed: 1), .init(["b"], size: 300_001, seed: 2), .init(["c"], size: 300_001, seed: 3)],
                                              pieceLength: 65_536, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let client = try TestClient { $0.torrentSeedPolicy = .forever } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await client.job(fixture, seedPolicy: .forever) { $0.torrent?.files[1].wanted = false }
        var log = EventLog(client.client.start(job, resume: false))
        let first = try #require(await log.finish())
        job.status = .completed
        job.finalPath = first.partPath
        job.torrent = log.lastState
        // Seeds after a restart, although some pieces are not whole.
        await client.client.pause(job.id)
        log = EventLog(client.client.start(job, resume: true))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        #expect(await client.client.session(job.id)?.content?.picker.isComplete == true)
        await client.client.pause(job.id)

        var files = try #require(job.torrent?.files)
        files[1].wanted = true
        let state = try await client.client.reopen(job, files: files)
        job.status = .running
        job.finalPath = nil
        job.explicitName = true
        job.torrent = state
        log = EventLog(client.client.start(job, resume: true))
        let second = try #require(await log.finish())
        #expect(second.partPath == first.partPath && fixture.matches(URL(filePath: second.partPath)))
        // Whole pieces of the other files were not fetched again.
        let total = log.lastState?.downloadedBytes ?? .max
        let limit: Int64 = 600_002 + 9 * 65_536
        #expect(total < limit)
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func partSuffixAndFullAllocation() async throws {
        let seeder = try TestClient()
        try await seeder.seed(album)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient {
            $0.torrentPartSuffix = true
            $0.torrentPreallocation = .full
        } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await leecher.job(album) { $0.speedLimit = 250_000; $0.torrent?.options.inOrder = true }
        var log = EventLog(leecher.client.start(job, resume: false))
        let root = text(leecher.downloads) + "/album.macdmpart"
        await eventually { names(root).contains("one.bin.part") && names(root + "/disc") == ["two.bin.part"] }
        // The name is there a moment before the space.
        await eventually {
            var information = stat()
            return stat(root + "/disc/two.bin.part", &information) == 0 && Int64(information.st_blocks) * 512 >= 900_003
        }
        // The first file is complete long before the second.
        await eventually { names(root).contains("one.bin") }
        #expect(names(root + "/disc") == ["two.bin.part"] || log.finished != nil)
        await leecher.client.pause(job.id)
        // Turned off meanwhile: the names go back.
        await leecher.changeSettings { $0.torrentPartSuffix = false }
        job.speedLimit = nil
        log = EventLog(leecher.client.start(job, resume: true))
        let finished = try #require(await log.finish())
        #expect(album.matches(URL(filePath: finished.partPath)))
        #expect(names(finished.partPath) == ["disc", "empty.txt", "one.bin"] && names(finished.partPath + "/disc") == ["two.bin"])
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func completeFilesInTheDestinationAreTaken() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        _ = try album.write(to: client.downloads)
        let first = EventLog(client.client.start(try await client.job(album), resume: false))
        #expect(await first.finish()?.partPath == text(client.downloads) + "/album")
        #expect(names(text(client.downloads)) == ["album"] && first.lastState?.downloadedBytes == 0)

        // One byte is wrong: they are left alone, unless the owner vouches for them.
        let trusting = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let path = try album.write(to: trusting.downloads)
        let file = try FileHandle(forUpdating: path.appending(path: "one.bin"))
        try file.write(contentsOf: Data([1, 2, 3, 4]))
        try file.close()
        let job = try await trusting.job(album)
        let second = EventLog(trusting.client.start(job, resume: false))
        await eventually { names(text(trusting.downloads)).count == 2 }
        #expect(second.finished == nil)
        await trusting.client.cancel(job.id, deleteFiles: true)
        #expect(names(text(trusting.downloads)) == ["album"])
        let third = EventLog(trusting.client.start(try await trusting.job(album) { $0.torrent?.options.skipsCheck = true }, resume: false))
        #expect(await third.finish()?.partPath == path.path(percentEncoded: false))
        await client.client.shutDown()
        await trusting.client.shutDown()
    }

    @Test func whatIsDeletedIsOnlyTheTorrents() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let job = try await client.seedJob(album)
        let path = try #require(job.finalPath)
        #expect(await client.client.filesOnDisk(job).map(text) == [path])
        try Data().write(to: URL(filePath: path + "/disc/mine"))
        let single = await client.client.filesOnDisk(job)
        #expect(single.map(\.lastPathComponent).sorted() == ["empty.txt", "one.bin", "two.bin"])
        await client.client.shutDown()
    }
}

extension TorrentSession {
    /// On the session's own queue, so that a fast check cannot end first.
    func cancelDuringCheck() async {
        async let check: Void = recheck()
        if await reaches(.checking) { cancelCheck() }
        await check
    }
}
