import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// The parts without a network: picker, choker, limiter, schedule, storage.

private func geometry(pieces: Int, blocks: Int = 2) throws -> PieceGeometry {
    let length = blocks * PieceGeometry.blockSize
    return PieceGeometry(try Metainfo(torrentFile: TorrentFixture.single("g", size: Int64(pieces * length), pieceLength: length).metainfo))
}

private func block(_ geometry: PieceGeometry, _ request: BlockRequest) -> Data { Data(count: request.length) }

@Test func pickerFinishesPiecesBeforeStartingOthersAndTakesTheRarest() throws {
    let geometry = try geometry(pieces: 8)
    var done = Bitfield(count: 8)
    for piece in 0..<4 { done[piece] = true }
    var picker = PiecePicker(geometry: geometry, verified: done, priorities: Array(repeating: 0, count: 8))
    let all = Bitfield(count: 8, filled: true)
    var common = all
    common[6] = false
    picker.addSource(all)
    picker.addSource(common)
    // Piece 6 is the only one with a single copy.
    let first = picker.pick(for: 1, have: all, count: 1)
    #expect(first == [BlockRequest(piece: 6, offset: 0, length: 16_384)])
    #expect(picker.pick(for: 1, have: all, count: 1) == [BlockRequest(piece: 6, offset: 16_384, length: 16_384)])
    #expect(picker.pick(for: 2, have: common, count: 2).map(\.piece) != [6, 6])

    // Priority beats rarity.
    var priorities: [Int?] = Array(repeating: 0, count: 8)
    priorities[7] = 1
    priorities[5] = nil
    var other = PiecePicker(geometry: geometry, verified: done, priorities: priorities)
    other.addSource(all)
    other.addSource(common)
    let order = other.pick(for: 1, have: all, count: 100).map(\.piece)
    #expect(order.prefix(4) == [7, 7, 6, 6])
    #expect(!order.contains(5) && order.count == 6)
}

@Test func pickerStartsAtRandom() throws {
    let geometry = try geometry(pieces: 64)
    var firsts: Set<Int> = []
    for _ in 0..<40 {
        var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 64), priorities: Array(repeating: 0, count: 64))
        firsts.formUnion(picker.pick(for: 1, have: Bitfield(count: 64, filled: true), count: 1).map(\.piece))
    }
    #expect(firsts.count > 10)
}

@Test func pickerEndGameAndCancel() throws {
    let geometry = try geometry(pieces: 1, blocks: 4)
    let all = Bitfield(count: 1, filled: true)
    var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 1), priorities: [0])
    picker.addSource(all)
    picker.addSource(all)
    #expect(picker.pick(for: 1, have: all, count: 4).count == 4)
    let extra = picker.pick(for: 2, have: all, count: 10)
    #expect(extra.count == 4)
    #expect(picker.pick(for: 2, have: all, count: 10).isEmpty)
    guard case .accepted(let cancel, nil) = picker.receive(extra[0], block(geometry, extra[0]), from: 2) else { return #expect(Bool(false)) }
    #expect(cancel == [1])
    guard case .unwanted = picker.receive(extra[0], block(geometry, extra[0]), from: 1) else { return #expect(Bool(false)) }
    // Source 1 leaves; what only it had goes back, what 2 also has does not.
    picker.removeSource(1, all)
    #expect(picker.pick(for: 3, have: all, count: 10).count == 3)
}

@Test func pickerRetriesAFailedPieceFromOneSource() throws {
    let geometry = try geometry(pieces: 2)
    let all = Bitfield(count: 2, filled: true)
    var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 2), priorities: [0, nil])
    for _ in 1...3 { picker.addSource(all) }
    let requests = picker.pick(for: 1, have: all, count: 1) + picker.pick(for: 2, have: all, count: 1)
    _ = picker.receive(requests[0], block(geometry, requests[0]), from: 1)
    guard case .accepted(_, let completed?) = picker.receive(requests[1], block(geometry, requests[1]), from: 2) else { return #expect(Bool(false)) }
    #expect(completed.suppliers == [1, 2])
    picker.pieceFailed(0, excluding: nil)
    #expect(picker.pick(for: 3, have: all, count: 1).count == 1)
    #expect(picker.pick(for: 1, have: all, count: 5).isEmpty)
    // Its source leaves in the middle: another starts from the beginning.
    picker.removeSource(3, all)
    let again = picker.pick(for: 1, have: all, count: 5)
    #expect(again.count == 2)
    for request in again { _ = picker.receive(request, block(geometry, request), from: 1) }
    picker.pieceFailed(0, excluding: 1)
    #expect(picker.pick(for: 1, have: all, count: 5).isEmpty)
    #expect(picker.pick(for: 2, have: all, count: 5).count == 2)
}

@Test func pickerLetsTheOnlySourceTryAgain() throws {
    let geometry = try geometry(pieces: 1)
    let all = Bitfield(count: 1, filled: true)
    var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 1), priorities: [0])
    picker.addSource(all)
    for request in picker.pick(for: 1, have: all, count: 2) { _ = picker.receive(request, block(geometry, request), from: 1) }
    picker.pieceFailed(0, excluding: 1)
    #expect(picker.pick(for: 1, have: all, count: 2).count == 2)
    picker.releaseAll(of: 1)
    picker.addSource(all)
    #expect(picker.pick(for: 1, have: all, count: 2).isEmpty)
    #expect(picker.pick(for: 2, have: all, count: 2).count == 2)
}

@Test func pickerKeepsWithinItsCache() throws {
    let geometry = try geometry(pieces: 10, blocks: 4)
    let all = Bitfield(count: 10, filled: true)
    var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 10), priorities: Array(repeating: 0, count: 10), cacheLimit: 150_000)
    picker.addSource(all)
    let blocks = picker.pick(for: 1, have: all, count: 1_000)
    #expect(blocks.count == 8 && picker.bufferedBytes == 131_072)
    for request in blocks where request.piece == blocks[0].piece { _ = picker.receive(request, block(geometry, request), from: 1) }
    #expect(picker.pick(for: 1, have: all, count: 1_000).isEmpty)
    picker.pieceVerified(blocks[0].piece)
    #expect(picker.pick(for: 1, have: all, count: 1_000).count == 4)
}

/// Random use against a simple model: nothing is lost, handed out twice, or left behind.
@Test func pickerSurvivesRandomUse() throws {
    var random = SeededGenerator(state: 7)
    for round in 0..<30 {
        let count = Int.random(in: 1...20, using: &random)
        let geometry = try geometry(pieces: count, blocks: 4)
        var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: count),
                                 priorities: (0..<count).map { _ in Int.random(in: -1...2, using: &random) == 2 ? nil : 0 }, cacheLimit: 300_000)
        let seed = Bitfield(count: count, filled: true)
        var sources: [SourceID: (have: Bitfield, asked: Set<BlockRequest>)] = [0: (seed, [])]
        picker.addSource(seed)
        var next = 1
        for step in 0..<20_000 where !picker.isComplete {
            let id = sources.keys.randomElement(using: &random)!
            switch Int.random(in: 0..<12, using: &random) {
            case 0 where sources.count < 6 && step < 5_000:
                var have = Bitfield(count: count)
                for piece in 0..<count where Bool.random(using: &random) { have[piece] = true }
                sources[next] = (have, [])
                picker.addSource(have)
                next += 1
            case 1 where id != 0:
                picker.removeSource(id, sources[id]!.have)
                sources[id] = nil
            case 2:
                picker.releaseAll(of: id)
                sources[id]!.asked = []
            case 3 where id != 0:
                let piece = Int.random(in: 0..<count, using: &random)
                if !sources[id]!.have[piece] {
                    sources[id]!.have[piece] = true
                    picker.sourceGained(piece, sources[id]!.have)
                }
            case 4...7:
                let blocks = picker.pick(for: id, have: sources[id]!.have, count: Int.random(in: 1...8, using: &random))
                #expect(blocks.allSatisfy { sources[id]!.have[$0.piece] && geometry.contains($0) && !sources[id]!.asked.contains($0) })
                sources[id]!.asked.formUnion(blocks)
            default:
                guard let request = sources[id]!.asked.randomElement(using: &random) else { continue }
                sources[id]!.asked.remove(request)
                guard case .accepted(let cancelled, let completed) = picker.receive(request, block(geometry, request), from: id) else { continue }
                for other in cancelled { sources[other]?.asked.remove(request) }
                if let completed {
                    #expect(completed.parts.reduce(0) { $0 + $1.count } == geometry.size(of: completed.piece))
                    if Int.random(in: 0..<5, using: &random) == 0 { picker.pieceFailed(completed.piece, excluding: nil) } else { picker.pieceVerified(completed.piece) }
                }
            }
            #expect(picker.bufferedBytes >= 0 && picker.bufferedBytes <= 300_000)
        }
        #expect(picker.isComplete, "round \(round)")
        #expect(picker.bufferedBytes == 0)
    }
}

@Test func choking() {
    var choker = Choker()
    func peers(_ rates: [Double], snubbed: Set<Int> = []) -> [Choker.Candidate] {
        rates.enumerated().map { Choker.Candidate(id: $0.offset, rate: $0.element, isSnubbed: snubbed.contains($0.offset)) }
    }
    #expect(choker.choose(peers([1, 2, 3]), slots: 4, now: .zero) == [0, 1, 2])
    let many = peers([1, 2, 3, 40, 50, 60, 7, 8])
    let first = choker.choose(many, slots: 4, now: .zero)
    #expect(first.isSuperset(of: [3, 4, 5]) && first.count == 4)
    let optimistic = choker.optimistic
    #expect(choker.choose(many, slots: 4, now: .seconds(10)) == first && choker.optimistic == optimistic)
    _ = choker.choose(many, slots: 4, now: .seconds(30))
    #expect(choker.optimistic != optimistic && choker.optimistic != nil)
    let snubbed = choker.choose(peers([90, 1, 2, 3, 4, 5], snubbed: [0]), slots: 3, now: .seconds(31))
    #expect(snubbed.isSuperset(of: [5, 4]) && snubbed.count == 3)
    #expect(choker.choose(many, slots: 1, now: .seconds(60)) == [5])
}

@Test func tokenBucket() async {
    let clock = ManualClock()
    let bucket = TokenBucket(rate: 1_000_000, time: .make(clock))
    #expect(bucket.charge(250_000) == .zero)
    #expect(abs(bucket.charge(500_000).seconds - 0.5) < 0.001)
    await clock.advance(by: .milliseconds(500))
    #expect(bucket.charge(0) == .zero)
    #expect(abs(bucket.charge(1_000).seconds - 0.001) < 0.0001)
    bucket.setRate(nil)
    #expect(bucket.charge(1 << 30) == .zero && !bucket.isLimited)
    // 60 seconds with many users of one bucket: within the burst of the exact amount.
    bucket.setRate(300_000)
    let start = clock.now
    var moved = 0
    while start.duration(to: clock.now) < .seconds(60) {
        moved += 16_384
        await clock.advance(by: bucket.charge(16_384))
    }
    #expect(abs(Double(moved) / 60 / 300_000 - 1) < 0.02)
}

private let none = AnnounceResponse(interval: 1800, peers: [])

@Test func T20_announceTimesFollowTheSpec() throws {
    func minutes(_ value: Double) -> Duration { .seconds(value * 60) }
    var schedule = TrackerSchedule([["http://a.test/1", "http://b.test/2"], ["udp://c.test:3"]], shuffle: { _ in })
    var due = schedule.due(.zero)
    #expect(due.map(\.address) == ["http://a.test/1", "udp://c.test:3"] && due.allSatisfy { $0.event == .started })
    #expect(schedule.due(minutes(100)).isEmpty)
    schedule.succeeded(due[1], AnnounceResponse(interval: 5, peers: []), now: .zero)

    // Tier 1: the second tracker is tried at once, then the whole tier backs off 1, 2, 5, 15, 30, 30.
    schedule.failed(due[0], "x", now: .zero)
    due = schedule.due(.zero)
    #expect(due.map(\.address) == ["http://b.test/2"])
    schedule.failed(due[0], "x", now: .zero)
    var now = Duration.zero
    for wait in [1.0, 2, 5, 15, 30, 30] {
        #expect(schedule.due(now + minutes(wait) - .seconds(1)).filter { $0.tier == 0 }.isEmpty)
        now += minutes(wait)
        for name in ["a.test", "b.test"] {
            let round = schedule.due(now).filter { $0.tier == 0 }
            #expect(round.count == 1 && round[0].address.contains(name) && round[0].event == .started)
            schedule.failed(round[0], "x", now: now)
        }
    }
    // B works again: it stays first, and its interval counts.
    now += minutes(30)
    schedule.failed(schedule.due(now).first { $0.tier == 0 }!, "x", now: now)
    schedule.succeeded(schedule.due(now).first { $0.tier == 0 }!, AnnounceResponse(interval: 600, minimumInterval: 300, peers: [], seeds: 3), now: now)
    #expect(schedule.addresses[0] == ["http://b.test/2", "http://a.test/1"])
    #expect(schedule.rows(now)[0].status == .working && schedule.rows(now)[0].seeds == 3 && schedule.rows(now)[0].nextAnnounce == minutes(10))
    #expect(schedule.rows(now)[0].host == "b.test")
    #expect(schedule.due(now + minutes(9.9)).isEmpty)
    schedule.announceSoon(now + minutes(1))
    #expect(schedule.due(now + minutes(4.9)).isEmpty)
    let asked = schedule.due(now + minutes(5))
    #expect(asked.map(\.event) == [.none])
    schedule.succeeded(asked[0], none, now: now + minutes(5))

    schedule.downloadCompleted(now + minutes(6))
    let completed = schedule.due(now + minutes(6)).first { $0.tier == 0 }!
    #expect(completed.event == .completed)
    schedule.succeeded(completed, none, now: now + minutes(6))
    // Tier 2 was never told about the completion.
    #expect(schedule.stop().map { $0.map(\.event) } == [[.stopped], [.completed, .stopped]])
    #expect(schedule.stop().isEmpty)
}

@Test func T20_announceIntervalHasAMinimum() {
    var schedule = TrackerSchedule([["http://a.test/1"]])
    schedule.succeeded(schedule.due(.zero)[0], AnnounceResponse(interval: -5, minimumInterval: .max, peers: []), now: .zero)
    #expect(schedule.due(.seconds(86_399)).isEmpty)
    #expect(schedule.due(.seconds(86_400)).count == 1)
    schedule.succeeded(.init(tier: 0, address: "http://a.test/1", event: .none), AnnounceResponse(interval: 1, peers: []), now: .zero)
    #expect(schedule.due(.seconds(59)).isEmpty && schedule.due(.seconds(60)).count == 1)
    schedule.merge([["http://a.test/1", "http://new.test/"]], now: .seconds(60))
    #expect(schedule.addresses == [["http://a.test/1"], ["http://new.test/"]])
}

@Test func storageRefusesWhatIsOutsideAndSurvivesSelectionChanges() async throws {
    let folder = try TemporaryDirectory()
    let fixture = TorrentFixture.multiple("s", [.init(["a"], size: 20_000, seed: 1), .init(["b"], size: 20_000, seed: 2)], pieceLength: 16_384)
    let metainfo = try Metainfo(torrentFile: fixture.metainfo)
    let layout = FileLayout(directory: folder.url.path(percentEncoded: false), root: "s.macdmpart", metainfo: metainfo, wanted: [true, false])
    let storage = TorrentStorage(geometry: PieceGeometry(metainfo), layout: layout, isWritable: true)
    #expect(try await storage.prepare() == [false, false])
    try await storage.write(fixture.data(offset: 16_384, length: 16_384), piece: 1)
    await #expect(throws: StorageError.self) { try await storage.write(Data(count: 5), piece: 0) }
    await #expect(throws: StorageError.self) { try await storage.write(Data(count: 16_384), piece: 3) }
    await #expect(throws: StorageError.self) { try await storage.read(piece: 2, offset: 0, length: 16_384) }

    let root = folder.url.appending(path: "s.macdmpart")
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false)) }
    #expect(exists("a") && !exists("b") && exists(".macdm-pad/1"))
    // Sparse, at full length.
    let size = try FileManager.default.attributesOfItem(atPath: root.appending(path: "a").path(percentEncoded: false))[.size] as? Int
    #expect(size == 20_000)
    try await storage.setWanted([true, true], keeping: [])
    #expect(exists("b") && !exists(".macdm-pad/1"))
    #expect(try await storage.read(piece: 1, offset: 0, length: 16_384) == fixture.data(offset: 16_384, length: 16_384))
    #expect(try await storage.readForUpload(BlockRequest(piece: 1, offset: 100, length: 5_000)) == fixture.data(offset: 16_484, length: 5_000))
    try await storage.setWanted([true, false], keeping: [])
    #expect(!exists("b") && exists(".macdm-pad/1"))

    // An existing name is never replaced.
    try Data("mine".utf8).write(to: folder.url.appending(path: "s"))
    let final = try await storage.finish(name: "s", magnet: "magnet:?xt=urn:btih:\(fixture.infoHashHex)")
    #expect(final == folder.url.appending(path: "s (1)").path(percentEncoded: false))
    #expect(try Data(contentsOf: folder.url.appending(path: "s")) == Data("mine".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: final) == ["a"])

    // Marked as downloaded, without a tracker.
    let file = URL(filePath: final).appending(path: "a")
    let quarantine = try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
    #expect(quarantine?[kLSQuarantineAgentNameKey as String] as? String == "MacDM")
    var buffer = [UInt8](repeating: 0, count: 1_000)
    let length = getxattr(file.path(percentEncoded: false), "com.apple.metadata:kMDItemWhereFroms", &buffer, buffer.count, 0, 0)
    let origins = try PropertyListSerialization.propertyList(from: Data(buffer.prefix(max(0, length))), format: nil) as? [String]
    #expect(origins == ["magnet:?xt=urn:btih:\(fixture.infoHashHex)"])
}

@Test func resumeRecordIsFastAndChecked() throws {
    let folder = try TemporaryDirectory()
    let files = TorrentFiles(paths: folder.paths)
    let hash = InfoHash(v1: Digest20(Data(repeating: 3, count: 20))!)
    let resume = TorrentResume(infoHash: hash.hex, jobID: UUID(), pieces: Bitfield(count: 50_000, filled: true).data, path: "/x.macdmpart",
                               files: Array(repeating: .init(wanted: true, priority: 0), count: 100), peers: Array(repeating: "1.2.3.4:5", count: 200))
    try files.saveResume(resume, for: hash)
    #expect(files.loadResume(hash) == resume)
    #expect(files.allResumes() == [resume])
    let time = ContinuousClock().measure { _ = try? JSONEncoder().encode(resume) }
    #expect(time < .milliseconds(10), "\(time)")
    // Another torrent's record, and damage.
    let other = InfoHash(v1: Digest20(Data(repeating: 4, count: 20))!)
    try FileManager.default.copyItem(at: files.resumeURL(hash), to: files.resumeURL(other))
    #expect(files.loadResume(other) == nil)
    try Data("{".utf8).write(to: files.resumeURL(hash))
    #expect(files.loadResume(hash) == nil)
    files.deleteResume(hash)
    #expect(files.loadResume(hash) == nil)
}

@Test func pieceRunsAreCoalesced() async throws {
    let fixture = TorrentFixture.single("r", size: 2_000 * 16_384, pieceLength: 16_384)
    let metainfo = try Metainfo(torrentFile: fixture.metainfo)
    let layout = FileLayout(directory: "/nowhere", root: "r", metainfo: metainfo, wanted: [true])
    let storage = TorrentStorage(geometry: PieceGeometry(metainfo), layout: layout, isWritable: false)
    var content = TorrentContent(metainfo: metainfo, files: metainfo.state().files, storage: storage, path: "", isFinished: false, strategy: RarestFirst())
    #expect(content.pieceRuns().count == 1)
    var verified = Bitfield(count: 2_000)
    for piece in stride(from: 0, to: 2_000, by: 2) { verified[piece] = true }
    content.setVerified(verified, strategy: RarestFirst())
    let runs = content.pieceRuns()
    #expect(runs.count <= 500)
    #expect(runs.first?.start == 0 && runs.last?.end == fixture.totalLength)
    #expect(runs.reduce(0) { $0 + $1.cursor - $1.start } == content.received && content.received == fixture.totalLength / 2)
    #expect(zip(runs, runs.dropFirst()).allSatisfy { $0.end == $1.start })
}
