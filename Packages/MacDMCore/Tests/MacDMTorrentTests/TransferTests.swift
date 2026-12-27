import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

// Whole transfers between clients in this process, over loopback.
@Suite(.serialized) struct TransferTests {
    private func transfer(_ fixture: TorrentFixture) async throws {
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let leecher = try TestClient()
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        #expect(finished.partPath == leecher.downloads.appending(path: fixture.name).path(percentEncoded: false))
        #expect(finished.bytes == fixture.totalLength)
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(log.lastState?.downloadedBytes == fixture.totalLength)
        let record = try #require(TorrentFiles(paths: leecher.folder.paths).loadResume(InfoHash(v1: Digest20(fixture.infoHash)!)))
        #expect(Bitfield(count: fixture.pieceCount, wire: record.pieces)?.isComplete == true)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T5_seederToLeecherOverTheHTTPTracker() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("big file.bin", size: 64 * mebibyte + 12_345, trackers: [[tracker.httpURL]])
        try await transfer(fixture)
        await eventually { tracker.announces().filter { $0.event == "stopped" }.count == 2 }
        let leecher = tracker.announces().filter { $0.peerID != tracker.announces().first?.peerID }
        #expect(leecher.map(\.event) == ["started", "completed", "stopped"])
        #expect(leecher.first?.left == fixture.totalLength && leecher.last?.left == 0)
        #expect(leecher.last?.downloaded == fixture.totalLength)
        #expect(LoopbackGuard.violations.isEmpty || !LoopbackGuard.violations.contains { $0.contains("127") })
    }

    @Test func T6_seederToLeecherOverTheUDPTracker() async throws {
        let tracker = try await TorrentTracker.start()
        try await transfer(.single("udp.bin", size: 5 * mebibyte, trackers: [[tracker.udpURL]]))
        await eventually { tracker.announces().filter { $0.event == "stopped" }.count == 2 }
        #expect(tracker.announces().allSatisfy { $0.protocol == "udp" })
    }

    @Test func T7_unwantedFileIsNotCreated() async throws {
        let tracker = try await TorrentTracker.start()
        // Sizes that make pieces straddle every boundary, an empty file, and padding.
        let fixture = TorrentFixture.multiple("album", [
            .init(["one.bin"], size: 700_001, seed: 1),
            .init(["disc 2", "two.bin"], size: 900_003, seed: 2),
            .init([".pad", "77"], size: 77, isPadding: true),
            .init(["empty.txt"], size: 0),
            .init(["disc 2", "three.bin"], size: 500_005, seed: 3),
        ], trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)

        let leecher = try TestClient()
        let job = try await leecher.job(fixture) { $0.torrent?.files[1].wanted = false }
        #expect(job.torrent?.files.count == 4)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        let root = URL(filePath: finished.partPath)
        #expect(fixture.matches(root, skipping: [1]))
        #expect(finished.bytes == 1_200_006)
        let names = try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
        #expect(names == ["disc 2", "disc 2/three.bin", "empty.txt", "one.bin"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: leecher.downloads.path(percentEncoded: false)) == ["album"])
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func selectionChangesWhileRunning() async throws {
        let fixture = TorrentFixture.multiple("set", [.init(["a"], size: 600_001, seed: 1), .init(["b"], size: 600_001, seed: 2)])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { $0.defaultJobLimit = 0 } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await leecher.job(TorrentFixture.multiple("set", fixture.files, trackers: [["http://127.0.0.1:9/a"]])) {
            $0.torrent?.files[1].wanted = false
            $0.speedLimit = 400_000
        }
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { (log.progress.last?.received ?? 0) > 0 }
        var files = try #require(job.torrent?.files)
        files[1].wanted = true
        files[1].priority = 1
        await leecher.client.setFileSelection(job.id, files)
        await leecher.client.setLimits(global: nil, perJob: [:])
        let finished = try #require(await log.finish())
        #expect(finished.bytes == 1_200_002)
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(log.lastState?.files == files)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T8_corruptSeederIsBanned() async throws {
        let fixture = TorrentFixture.single("t8.bin", size: 16 * mebibyte, pieceLength: 128 * 1024, trackers: [["http://127.0.0.1:9/a"]])
        let bad = try await ScriptedSeeder.start(fixture) { offset, length in
            var data = fixture.data(offset: offset, length: length)
            data[data.startIndex] ^= 0xFF
            return data
        }
        let good = [try TestClient(), try TestClient()]
        for client in good { try await client.seed(fixture) }
        let ports = [bad.port] + good.compactMap { $0.client.portStatus.listening }
        #expect(ports.count == 3)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { ports } }
        // Slow enough for the bad peer to get its share before the others are done.
        let job = try await leecher.job(fixture) { $0.speedLimit = 8 << 20 }
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await !session.banned.isEmpty }
        let banned = await session.banned
        #expect(banned.map(\.port) == [bad.port])
        #expect(await session.strikes.filter { $0.key.port != bad.port }.isEmpty)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(bad.served > 0)
        await leecher.client.shutDown()
        for client in good { await client.client.shutDown() }
    }

    #if DEBUG
    @Test func T9_killedLeecherKeepsItsPieces() async throws {
        let fixture = TorrentFixture.single("t9.bin", size: 16 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient()
        let seeding = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let folder = try TemporaryDirectory()

        let first = try TestClient(folder: folder) { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await first.job(fixture)
        job.speedLimit = 1 << 20
        let log = EventLog(first.client.start(job, resume: false))
        let store = TorrentFiles(paths: folder.paths)
        let hash = InfoHash(v1: Digest20(fixture.infoHash)!)
        func saved() -> Int { store.loadResume(hash).flatMap { Bitfield(count: fixture.pieceCount, wire: $0.pieces) }?.setCount ?? 0 }
        // The regular checkpoints, every 5 seconds, are all that a killed process leaves behind.
        await eventually(within: .seconds(40)) { saved() >= fixture.pieceCount * 2 / 5 }
        await first.client.session(job.id)?.abandon()
        #expect(log.finished == nil)
        let kept = saved()
        // What was on its way to the first one still counts as uploaded.
        await eventually { await seeder.client.torrentSnapshot(seeding.job.id)?.peers.isEmpty == true }

        let before = await seeder.client.torrentSnapshot(seeding.job.id)?.uploadedBytes ?? 0
        let second = try TestClient(folder: folder) { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        job.speedLimit = nil
        let finished = try #require(await EventLog(second.client.start(job, resume: true)).finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        let after = await seeder.client.torrentSnapshot(seeding.job.id)?.uploadedBytes ?? 0
        #expect(after - before == Int64(fixture.pieceCount - kept) * Int64(fixture.pieceLength))
        await second.client.shutDown()
        await seeder.client.shutDown()
    }
    #endif

    @Test func T10_missingResumeFileMeansChecking() async throws {
        let fixture = TorrentFixture.single("t10.bin", size: 32 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient()
        let seeding = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await leecher.job(fixture)
        job.speedLimit = 8 << 20
        let first = EventLog(leecher.client.start(job, resume: false))
        await eventually { (first.progress.last?.received ?? 0) > 8 * mebibyte }
        await leecher.client.pause(job.id)
        await eventually { first.isOver }
        let kept = try #require(first.paused?.receivedBytes)
        #expect(kept > 8 * mebibyte && kept < fixture.totalLength)
        // It counts what it sent until it knows that nobody listens any more.
        await eventually { await seeder.client.torrentSnapshot(seeding.job.id)?.peers.isEmpty == true }

        TorrentFiles(paths: leecher.folder.paths).deleteResume(InfoHash(v1: Digest20(fixture.infoHash)!))
        let before = await seeder.client.torrentSnapshot(seeding.job.id)?.uploadedBytes ?? 0
        job.speedLimit = nil
        let second = EventLog(leecher.client.start(job, resume: true))
        let finished = try #require(await second.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        let after = await seeder.client.torrentSnapshot(seeding.job.id)?.uploadedBytes ?? 0
        // A piece that was being checked at the pause may be on disk without being counted.
        #expect(after - before <= fixture.totalLength - kept && after - before > fixture.totalLength / 4)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T10_checkFilesFindsDamageAndCanBeStopped() async throws {
        let fixture = TorrentFixture.single("check.bin", size: 8 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        // All but the last piece is there already.
        let part = leecher.downloads.appending(path: "check.bin.macdmpart")
        let content = fixture.data(offset: 0, length: Int(fixture.totalLength) - fixture.pieceLength)
        try (content + Data(count: fixture.pieceLength)).write(to: part)
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: true))
        await eventually { log.progress.last?.received == Int64(content.count) }

        // Damage one piece behind the client's back.
        let handle = try FileHandle(forWritingTo: part)
        try handle.seek(toOffset: UInt64(3 * fixture.pieceLength + 5))
        try handle.write(contentsOf: Data([1, 2, 3, 4]))
        try handle.close()
        await leecher.client.recheck(job.id)
        await eventually { log.progress.last?.received == Int64(content.count - fixture.pieceLength) }
        await eventually { await leecher.client.torrentSnapshot(job.id)?.phase == .downloading }

        // Paused in the middle, or before it began: the next start checks again.
        await leecher.client.pause(job.id)
        await leecher.client.recheck(job.id)
        #expect(leecher.client.session(job.id) == nil)
        let hash = InfoHash(v1: Digest20(fixture.infoHash)!)
        #expect(TorrentFiles(paths: leecher.folder.paths).loadResume(hash)?.needsCheck == true)
        try content.prefix(4 * fixture.pieceLength).write(to: part)
        #expect(truncate(part.path(percentEncoded: false), off_t(fixture.totalLength)) == 0)
        let again = EventLog(leecher.client.start(job, resume: true))
        await eventually { again.progress.last?.received == Int64(4 * fixture.pieceLength) }

        let session = try #require(leecher.client.session(job.id))
        await session.pauseDuringCheck()
        // The log is filled by another task.
        await eventually { again.isOver && again.paused != nil }
        #expect(TorrentFiles(paths: leecher.folder.paths).loadResume(hash)?.needsCheck == true)

        await leecher.client.cancel(job.id, deleteFiles: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: leecher.downloads.path(percentEncoded: false)).isEmpty)
        #expect(TorrentFiles(paths: leecher.folder.paths).loadResume(hash) == nil)
    }

    @Test func T18_seedingStopsAtTheRatio() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("t18.bin", size: 6 * mebibyte + 1, trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        let (job, events) = try await seeder.seed(fixture, policy: .untilRatio(1.0))
        let leecher = try TestClient()
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))

        await eventually { events.isOver }
        #expect(events.lastState?.seeding == .stopped(.policyMet))
        #expect(events.lastState?.uploadedBytes == fixture.totalLength)
        #expect(log.lastState?.downloadedBytes == fixture.totalLength)
        await eventually { seeder.client.session(job.id) == nil && tracker.announces().contains { $0.event == "stopped" && $0.uploaded == fixture.totalLength } }

        // Started again with the goal already met, it does not go back on the network.
        let again = EventLog(seeder.client.start(job, resume: true))
        await eventually { again.isOver }
        #expect(again.lastState?.seeding == .stopped(.policyMet))
        await leecher.client.shutDown()
    }

    @Test func aFinishedDownloadSeedsFromWhereItWasMoved() async throws {
        let fixture = TorrentFixture.multiple("moved", [.init(["a"], size: 400_000, seed: 1), .init(["b"], size: 300_000, seed: 2)],
                                              trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let middle = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await middle.job(fixture, seedPolicy: .forever)
        let finished = try #require(await EventLog(middle.client.start(job, resume: false)).finish())
        await eventually { await middle.client.torrentSnapshot(job.id)?.phase == .seeding }
        await seeder.client.shutDown()

        // What the sort stage does.
        let sorted = middle.downloads.appending(path: "Other")
        try FileManager.default.createDirectory(at: sorted, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: URL(filePath: finished.partPath), to: sorted.appending(path: "moved"))
        job.status = .completed
        job.finalPath = sorted.appending(path: "moved").path(percentEncoded: false)
        let seeding = EventLog(middle.client.start(job, resume: true))
        await eventually { seeding.lastState != nil }

        let other = try #require(middle.client.portStatus.listening)
        let last = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [other] } }
        let result = try #require(await EventLog(last.client.start(try await last.job(fixture), resume: false)).finish())
        #expect(fixture.matches(URL(filePath: result.partPath)))

        await middle.client.setSeeding(job.id, active: false)
        await eventually { seeding.isOver }
        #expect(seeding.lastState?.seeding == .stopped(.byOwner))
        #expect(seeding.lastState?.uploadedBytes == fixture.totalLength)
        await last.client.shutDown()
    }

    @Test func T19_limitsHold() async throws {
        // Two transfers at once: one held back by the sender, one by the receiver.
        let slow = TorrentFixture.single("slow.bin", size: 8 * mebibyte, seed: 1, trackers: [["http://127.0.0.1:9/a"]])
        let fast = TorrentFixture.single("fast.bin", size: 24 * mebibyte, seed: 2, trackers: [["http://127.0.0.1:9/a"]])
        async let upload = rate(slow, seeder: { $0.torrentUploadLimit = 256 * 1024 }, jobLimit: nil)
        async let download = rate(fast, seeder: { _ in }, jobLimit: 1024 * 1024)
        let (up, down) = try await (upload, download)
        #expect(abs(up / (256 * 1024) - 1) < 0.1, "\(up)")
        #expect(abs(down / (1024 * 1024) - 1) < 0.1, "\(down)")
    }

    /// Bytes per second that arrive over 10 seconds, once steady.
    private func rate(_ fixture: TorrentFixture, seeder configure: (inout Settings) -> Void, jobLimit: Int64?) async throws -> Double {
        let seeder = try TestClient(configure)
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await leecher.job(fixture) { $0.speedLimit = jobLimit }
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await session.sessionDownloaded > 512 * 1024 }
        let (start, first) = (ContinuousClock.now, await session.sessionDownloaded)
        try await Task.sleep(for: .seconds(10))
        let bytes = await session.sessionDownloaded - first
        let elapsed = (ContinuousClock.now - start).seconds
        if jobLimit != nil { #expect(log.progress.last?.limiterActive == true) }
        await leecher.client.shutDown()
        await seeder.client.shutDown()
        return Double(bytes) / elapsed
    }

    @Test func T21_symbolicLinksAreNotFollowed() async throws {
        let outside = try TemporaryDirectory()
        let target = outside.url.appending(path: "precious")
        try Data("untouched".utf8).write(to: target)
        let fixture = TorrentFixture.multiple("links", [.init(["folder", "a"], size: 300_000)], trackers: [["http://127.0.0.1:9/a"]])
        let single = TorrentFixture.single("one.bin", size: 300_000, trackers: [["http://127.0.0.1:9/a"]])

        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let root = client.downloads.appending(path: "links.macdmpart")
        func expectRefusal(_ fixture: TorrentFixture, _ location: SourceLocation = #_sourceLocation) async throws {
            let log = EventLog(client.client.start(try await client.job(fixture), resume: false))
            await eventually(sourceLocation: location) { log.isOver }
            #expect(log.failure == .unsafePath, sourceLocation: location)
        }
        let manager = FileManager.default
        // The file itself, a folder on the way, the root, and a single file.
        try manager.createDirectory(at: root.appending(path: "folder"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: root.appending(path: "folder/a"), withDestinationURL: target)
        try await expectRefusal(fixture)
        try manager.removeItem(at: root.appending(path: "folder"))
        try manager.createSymbolicLink(at: root.appending(path: "folder"), withDestinationURL: outside.url)
        try await expectRefusal(fixture)
        try manager.removeItem(at: root)
        try manager.createSymbolicLink(at: root, withDestinationURL: outside.url)
        try await expectRefusal(fixture)
        try manager.createSymbolicLink(at: client.downloads.appending(path: "one.bin.macdmpart"), withDestinationURL: target)
        try await expectRefusal(single)

        #expect(try manager.contentsOfDirectory(atPath: outside.url.path(percentEncoded: false)) == ["precious"])
        #expect(try Data(contentsOf: target) == Data("untouched".utf8))
        await client.client.shutDown()
    }

    @Test(arguments: [false, true]) func T24_pauseDoesNotWaitForADeadTracker(isUDP: Bool) async throws {
        // Answers `started`, then stops answering.
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("t24.bin", size: mebibyte, trackers: [[isUDP ? tracker.udpURL : tracker.httpURL]])
        let polite = try TestClient()
        let job = try await polite.job(fixture)
        let log = EventLog(polite.client.start(job, resume: false))
        await eventually { await polite.client.torrentSnapshot(job.id)?.trackers.first?.status == .working }
        await polite.client.pause(job.id)
        await eventually { log.isOver }
        #expect(log.paused != nil)
        #expect(tracker.announces().map(\.event) == ["started", "stopped"])

        let gate = FakeTracker { request, _ in
            if request.event == .stopped { try await Task.sleep(for: .seconds(3600)) }
            return AnnounceResponse(interval: 1800, peers: [])
        }
        let stuck = try TestClient { _ in } environment: { $0.tracker = gate }
        let other = try await stuck.job(fixture)
        let second = EventLog(stuck.client.start(other, resume: false))
        await eventually { await stuck.client.torrentSnapshot(other.id)?.trackers.first?.status == .working }
        let start = ContinuousClock.now
        await stuck.client.shutDown()
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .seconds(2.5) && elapsed < .seconds(3.5), "\(elapsed)")
        await eventually { second.isOver }
        #expect(second.paused != nil)
        #expect(gate.all.map(\.request.event) == [.started, .stopped])
    }
}
