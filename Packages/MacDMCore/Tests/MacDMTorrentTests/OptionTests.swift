import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Super-seeding, order, limits of one torrent, and saving before sleep (spec/13 sections 20.8 to 20.10).

private let nowhere = [["http://127.0.0.1:9/a"]]

@Test func T56_eachPieceIsShownToOnePeerFirst() {
    var seeder = SuperSeeder(pieceCount: 6)
    let none = Bitfield(count: 6)
    // Three peers, three different pieces, and then nothing more until somebody else has them.
    let first = (1...3).compactMap { seeder.next(for: $0, none) }
    #expect(Set(first).count == 3)
    #expect(seeder.next(for: 1, none) == nil)
    var have = none
    have[first[0]] = true
    // Its own word proves nothing.
    #expect(seeder.reported(first[0], by: 1, isAlone: false).isEmpty && seeder.next(for: 1, have) == nil)
    // Another peer has it: it was passed on.
    #expect(seeder.reported(first[0], by: 2, isAlone: false) == [1])
    let second = seeder.next(for: 1, have)
    #expect(second != nil && !first.contains(second!))
    // Nobody may ask for what it was not shown.
    #expect(seeder.mayRequest(first[0], 1) && !seeder.mayRequest(first[1], 1))
    // A peer that leaves takes its secret along, so the piece is shown again.
    seeder.left(3, none)
    let rest = [4, 5, 6].compactMap { seeder.next(for: $0, none) }
    #expect(rest.contains(first[2]) && Set(rest).count == 3)
    // A single peer can pass nothing on.
    var alone = SuperSeeder(pieceCount: 2)
    let piece = alone.next(for: 1, Bitfield(count: 2))!
    #expect(alone.reported(piece, by: 1, isAlone: true) == [1])
}

@Suite(.serialized) struct OptionTests {
    @Test func T56_superSeedingFeedsThreeLeechersAndEndsWithASecondSeed() async throws {
        let fixture = TorrentFixture.single("t56.bin", size: 40 * 65_536, pieceLength: 65_536, trackers: nowhere)
        let seeder = try TestClient { $0.torrentUploadSlots = 8 } environment: { $0.tracker = FakeTracker.peers { [] } }
        var job = try await seeder.seedJob(fixture)
        job.torrent?.options.superSeeding = true
        let log = EventLog(seeder.client.start(job, resume: true))
        await eventually { await seeder.client.torrentSnapshot(job.id)?.phase == .seeding }
        let port = try #require(seeder.client.portStatus.listening)

        // By hand: what the protocol shows. No bitfield; one piece for each peer.
        var scripted: [ScriptedPeer] = []
        var shown: [Data] = []
        for index in 0..<3 {
            let peer = ScriptedPeer.connect(toPort: port)
            try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-leecher\(index)0000", reserved: [UInt8](repeating: 0, count: 8)))
            _ = try await peer.receive(exactly: 68)
            var message = try await peer.receiveMessage()
            while message == nil { message = try await peer.receiveMessage() }
            #expect(message?.id == 4)
            shown.append(message?.payload ?? Data())
            scripted.append(peer)
        }
        #expect(Set(shown).count == 3)
        // The second peer says that it has what the first was shown: the first is shown another one.
        try await scripted[1].send(ScriptedPeer.frame(4, shown[0]))
        let next = try await scripted[0].receiveMessage()
        #expect(next?.id == 4 && next.map { !shown.contains($0.payload) } == true)
        for peer in scripted { peer.close() }
        await eventually { await seeder.client.torrentSnapshot(job.id)?.peersConnected == 0 }

        // Real ones, which know each other and share.
        let ports = Mutex<[UInt16]>([port])
        var leechers: [(TestClient, EventLog)] = []
        for _ in 0..<3 {
            let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { ports.withLock { $0 } } }
            // Its port must be known to those that come later.
            let log = EventLog(leecher.client.start(try await leecher.job(fixture, seedPolicy: .forever), resume: false))
            await eventually { leecher.client.portStatus.listening != nil }
            ports.withLock { $0.append(leecher.client.portStatus.listening!) }
            leechers.append((leecher, log))
        }
        for (leecher, log) in leechers {
            let done = try #require(await log.finish())
            #expect(fixture.matches(URL(filePath: done.partPath)))
            _ = leecher
        }
        // The first of them that was complete was a second seed.
        await eventually { log.lastState?.options.superSeeding == false }
        #expect(await seeder.client.session(job.id)?.superSeeder == nil)
        #expect(await seeder.client.torrentSnapshot(job.id)?.phase == .seeding)
        for (leecher, _) in leechers { await leecher.client.shutDown() }
        await seeder.client.shutDown()
    }

    /// The pieces in the order in which they were asked for.
    private func order(_ fixture: TorrentFixture, _ options: TorrentOptions, priorities: [Int] = []) async throws -> [Int] {
        let asked = Mutex<[Int]>([])
        let pieceLength = Int64(fixture.pieceLength)
        let seeder = try await ScriptedSeeder.start(fixture) { offset, length in
            asked.withLock { if !$0.contains(Int(offset / pieceLength)) { $0.append(Int(offset / pieceLength)) } }
            return fixture.data(offset: offset, length: length)
        }
        let client = try TestClient { $0.torrentEncryption = .off } environment: { $0.tracker = FakeTracker.peers { [seeder.port] } }
        let job = try await client.job(fixture) { job in
            job.torrent?.options = options
            for (index, priority) in priorities.enumerated() { job.torrent?.files[index].priority = priority }
        }
        _ = try #require(await EventLog(client.client.start(job, resume: false)).finish())
        await client.client.shutDown()
        return asked.withLock { $0 }
    }

    @Test func T57_theOrderFollowsTheOption() async throws {
        // Files of 6, 5 and 4 pieces.
        let fixture = TorrentFixture.multiple("t57", [
            .init(["a.mkv"], size: 6 * 16_384, seed: 1), .init(["b.mkv"], size: 5 * 16_384, seed: 2), .init(["c.mkv"], size: 4 * 16_384, seed: 3),
        ], pieceLength: 16_384, trackers: nowhere)
        #expect(try await order(fixture, TorrentOptions(inOrder: true)) == Array(0..<15))
        #expect(try await order(fixture, TorrentOptions(inOrder: true, firstAndLastFirst: true)) == [0, 5, 6, 10, 11, 14, 1, 2, 3, 4, 7, 8, 9, 12, 13])
        let edges = try await order(fixture, TorrentOptions(firstAndLastFirst: true))
        #expect(Array(edges.prefix(6)) == [0, 5, 6, 10, 11, 14] && Set(edges).count == 15)
        // The priority of a file comes first.
        #expect(try await order(fixture, TorrentOptions(inOrder: true, firstAndLastFirst: true), priorities: [0, 1, -1])
            == [6, 10, 7, 8, 9, 0, 5, 1, 2, 3, 4, 11, 14, 12, 13])
    }

    @Test func T57_theOrderCanBeChangedWhileItRuns() async throws {
        let fixture = TorrentFixture.single("t57b.bin", size: 60 * 16_384, pieceLength: 16_384, trackers: nowhere)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let job = try await client.job(fixture)
        _ = client.client.start(job, resume: false)
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading }
        await client.client.setOptions(job.id, TorrentOptions(inOrder: true))
        let session = try #require(client.client.session(job.id))
        #expect(await session.picker(first: 3) == [0, 1, 2])
        await client.client.shutDown()
    }

    // MARK: T58

    /// Moves a clock on in small steps, shorter than the burst of a limiter, and waits each time until
    /// what the limits allow has arrived, but for three blocks. A wait that began only after the clock had
    /// moved ends a step later, so when nothing moves any more the clock goes on: the limiter makes up for
    /// it. How fast this Mac is has no influence on the outcome.
    private func measure(_ clock: ManualClock, _ rates: [Double], _ moved: @Sendable () async -> [Int64]) async {
        let start = await moved()
        var (passed, stops) = (0.0, 0)
        while passed < 10 {
            await clock.advance(by: .milliseconds(50))
            passed += 0.05
            var (last, since) = (await moved(), ContinuousClock.now)
            while !zip(zip(last, start), rates).allSatisfy({ Double($0.0 - $0.1) >= passed * $1 - 49_152 }) {
                try? await Task.sleep(for: .milliseconds(5))
                let new = await moved()
                if new != last { (last, since) = (new, .now) }
                guard ContinuousClock.now - since > .seconds(3) else { continue }
                stops += 1
                break
            }
            guard stops <= 20 else {
                Issue.record("after \(passed) s: \(zip(last, start).map { $0 - $1 }) of \(rates.map { $0 * passed })")
                return
            }
        }
        let end = await moved()
        for (index, rate) in rates.enumerated() {
            let measured = Double(end[index] - start[index]) / passed
            #expect(abs(measured - rate) <= rate * 0.1, "\(index): \(measured) instead of \(rate)")
        }
    }

    @Test func T58_uploadLimitsOfOneTorrentAndExemption() async throws {
        let fixtures = (0..<2).map { TorrentFixture.single("t58-\($0).bin", size: 12 * mebibyte, seed: $0 + 1, trackers: nowhere) }
        let clock = ManualClock()
        // The second torrent has a limit of its own, above the global one, which does not count for it.
        let seeder = try TestClient(clock: clock) { $0.torrentUploadLimit = 300_000 } environment: { $0.tracker = FakeTracker.peers { [] } }
        var jobs: [Job] = []
        for (index, fixture) in fixtures.enumerated() {
            var job = try await seeder.seedJob(fixture)
            if index == 1 { job.torrent?.options = TorrentOptions(uploadLimit: 600_000, ignoresGlobalLimits: true) }
            _ = seeder.client.start(job, resume: true)
            jobs.append(job)
        }
        let ids = jobs.map(\.id)
        await eventually { for id in ids where await seeder.client.torrentSnapshot(id)?.phase != .seeding { return false }; return true }
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        for fixture in fixtures { _ = leecher.client.start(try await leecher.job(fixture), resume: false) }
        await measure(clock, [300_000, 600_000]) {
            var result: [Int64] = []
            for id in ids { result.append(await seeder.client.session(id)?.uploaded ?? 0) }
            return result
        }
        await leecher.client.shutDown()
        async let end: Void = seeder.client.shutDown()
        for _ in 0..<5 { await clock.advance(by: .seconds(1)) }
        await end
    }

    @Test func T58_downloadLimitsOfOneTorrentAndExemption() async throws {
        let fixtures = (0..<2).map { TorrentFixture.single("t58d-\($0).bin", size: 12 * mebibyte, seed: $0 + 1, trackers: nowhere) }
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        for fixture in fixtures { try await seeder.seed(fixture) }
        let port = try #require(seeder.client.portStatus.listening)
        let clock = ManualClock()
        let leecher = try TestClient(clock: clock) { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var jobs: [Job] = []
        for (index, fixture) in fixtures.enumerated() {
            jobs.append(try await leecher.job(fixture) {
                guard index == 1 else { return }
                $0.speedLimit = 600_000
                $0.torrent?.options.ignoresGlobalLimits = true
            })
        }
        let ids = jobs.map(\.id)
        await leecher.client.setLimits(global: 300_000, perJob: [ids[1]: 600_000])
        for job in jobs { _ = leecher.client.start(job, resume: false) }
        await measure(clock, [300_000, 600_000]) {
            var result: [Int64] = []
            for id in ids { result.append(await leecher.client.session(id)?.sessionDownloaded ?? 0) }
            return result
        }
        async let end: Void = leecher.client.shutDown()
        for _ in 0..<5 { await clock.advance(by: .seconds(1)) }
        await end
        await seeder.client.shutDown()
    }

    @Test func T58_peersAndSlotsOfOneTorrent() async throws {
        let fixture = TorrentFixture.single("t58p.bin", size: 100_000, trackers: nowhere)
        let client = try TestClient { $0.torrentMaxPeersPerTorrent = 30 } environment: { $0.tracker = FakeTracker.peers { [] } }
        var job = try await client.seedJob(fixture)
        job.torrent?.options = TorrentOptions(maximumPeers: 7)
        _ = client.client.start(job, resume: true)
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        let session = try #require(client.client.session(job.id))
        #expect(await session.limits.maximumPeers == 7)
        #expect(await session.limits.uploadSlots == 4)
        await client.client.setOptions(job.id, TorrentOptions(uploadLimit: 0, maximumPeers: -1, uploadSlots: 9))
        #expect(await session.limits.maximumPeers == 30)
        #expect(await session.limits.uploadSlots == 9)
        // A change of the settings does not undo it.
        await client.changeSettings { $0.torrentUploadSlots = 6 }
        #expect(await session.limits.uploadSlots == 9)
        await client.client.shutDown()
    }

    // MARK: Saving before sleep

    @Test func T11_checkpointSavesEveryTorrentAtOnce() async throws {
        let clock = ManualClock()
        let fixtures = (0..<3).map { TorrentFixture.single("sleep\($0).bin", size: 20 * 16_384, seed: $0 + 1, pieceLength: 16_384, trackers: nowhere) }
        let half = Int64(10 * 16_384)
        var seeders: [ScriptedSeeder] = []
        for fixture in fixtures { seeders.append(try await ScriptedSeeder.start(fixture, knows: [fixture.infoHash]) { offset, length in offset < half ? fixture.data(offset: offset, length: length) : nil }) }
        let ports = seeders.map(\.port)
        // Its clock stands still, so nothing is saved on schedule.
        let client = try TestClient(clock: clock) { $0.torrentEncryption = .off } environment: { $0.tracker = FakeTracker.peers { ports } }
        for fixture in fixtures { _ = client.client.start(try await client.job(fixture) { $0.torrent?.options.inOrder = true }, resume: false) }
        let files = TorrentFiles(paths: client.folder.paths)
        let ids = client.client.activeIDs
        await eventually { for id in ids where await client.client.session(id)?.content?.received != half { return false }; return true }
        #expect(files.allResumes().allSatisfy { Bitfield(count: 20, wire: $0.pieces)?.setCount == 0 })
        await client.client.checkpoint()
        #expect(files.allResumes().count == 3 && files.allResumes().allSatisfy { Bitfield(count: 20, wire: $0.pieces)?.setCount == 10 })
        async let end: Void = client.client.shutDown()
        for _ in 0..<5 { await clock.advance(by: .seconds(1)) }
        await end
    }
}

extension TorrentSession {
    /// Which pieces would be started next for a source that has everything.
    func picker(first count: Int) -> [Int] {
        guard var picker = content?.picker, let geometry = content?.geometry else { return [] }
        let all = Bitfield(count: geometry.pieceCount, filled: true)
        picker.addSource(all)
        return picker.pick(for: 99, have: all, count: count * geometry.blockCount(of: 0)).map(\.piece)
    }
}
