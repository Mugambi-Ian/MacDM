import Foundation
import Network
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Spec/13 section 20.19. T69. What does not depend on the speed of the Mac is checked in every run;
// the figures are measured by hand:
//
//     MACDM_TORRENT_BENCH=1024 swift test -c release --no-parallel --filter BenchTests

extension Tag { @Tag static var slow: Self }

/// Counts how often somebody goes to sleep: each time is one wake-up.
private final class CountingClock: Clock, Sendable {
    let base: ManualClock
    let sleeps = Atomic(0)
    init(_ base: ManualClock) { self.base = base }
    var now: ManualClock.Instant { base.now }
    var minimumResolution: Duration { base.minimumResolution }
    func sleep(until deadline: ManualClock.Instant, tolerance: Duration?) async throws {
        sleeps.wrappingAdd(1, ordering: .relaxed)
        try await base.sleep(until: deadline, tolerance: tolerance)
    }
}

private final class CountingRealClock: Clock, Sendable {
    let base = ContinuousClock()
    let sleeps = Atomic(0)
    var now: ContinuousClock.Instant { base.now }
    var minimumResolution: Duration { base.minimumResolution }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        sleeps.wrappingAdd(1, ordering: .relaxed)
        try await base.sleep(until: deadline, tolerance: tolerance)
    }
}

/// Reading it afterwards means reading the disk.
private func dropFromMemory(_ file: URL) throws {
    let handle = try FileHandle(forUpdating: file)
    defer { try? handle.close() }
    let size = Int(try handle.seekToEnd())
    guard fsync(handle.fileDescriptor) == 0, let map = mmap(nil, size, PROT_READ, MAP_SHARED, handle.fileDescriptor, 0), map != MAP_FAILED
    else { throw POSIXError(.EIO) }
    defer { munmap(map, size) }
    guard msync(map, size, MS_INVALIDATE) == 0 else { throw POSIXError(.EIO) }
}

/// A file of zeros that takes no space.
private func sparseFile(_ folder: URL, _ size: Int64) throws -> URL {
    let url = folder.appending(path: "zeros.bin")
    guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else { throw POSIXError(.EIO) }
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(size))
    try handle.close()
    return url
}

private func job(_ client: TestClient, _ torrent: CreatedTorrent, at source: URL? = nil) async throws -> Job {
    let preview = try await client.client.inspect(.file(torrent.data))
    var job = Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)], destinationDirectory: client.downloads.path(percentEncoded: false),
                  totalBytes: preview.totalBytes, status: source == nil ? .running : .completed, torrent: preview.state)
    job.torrent?.seedPolicy = .forever
    if let source {
        job.finalPath = source.path(percentEncoded: false)
        job.torrent?.options.skipsCheck = true
    }
    return job
}

/// Info dictionaries are bencoded with sorted keys, which these are.
private func largeMetainfo(files: Int, pieces: Int, pieceLength: Int64) -> Data {
    var data = Data("d4:infod".utf8)
    let total = Int64(pieces) * pieceLength
    if files > 1 {
        data += Data("5:filesl".utf8)
        for index in 0..<files {
            let length = index < files - 1 ? 1_000 : total - Int64(files - 1) * 1_000
            let (folder, name) = ("folder \(index % 500)", "file \(index).bin")
            data += Data("d6:lengthi\(length)e4:pathl\(folder.utf8.count):\(folder)\(name.utf8.count):\(name)ee".utf8)
        }
        data += Data("e".utf8)
    } else {
        data += Data("6:lengthi\(total)e".utf8)
    }
    data += Data("4:name5:large12:piece lengthi\(pieceLength)e6:pieces\(pieces * 20):".utf8)
    data += Data((0..<(pieces * 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    return data + Data("ee".utf8)
}

@Suite(.serialized) struct PerformanceTests {
    /// The short way for plain names gives what sanitising gives.
    @Test func plainNamesAreWhatSanitisingLeavesAlone() {
        var generator = SystemRandomNumberGenerator()
        var plain = 0
        for _ in 0..<20_000 {
            let name = Data((0..<Int.random(in: 1...12, using: &generator)).map { _ in UInt8.random(in: 0x1E...0x82, using: &generator) })
            guard Metainfo.isPlain(name) else { continue }
            plain += 1
            let text = String(decoding: name, as: UTF8.self)
            #expect(FileName.sanitise(text) == text)
        }
        #expect(plain > 1_000)
        for name in ["", ".", "..", ".a", "a.", " a", "a ", "a/b", "a:b", "a\u{7F}b", "\u{E9}t\u{E9}"] { #expect(!Metainfo.isPlain(Data(name.utf8))) }
    }

    @Test func T69_eachPieceIsWrittenOnceAndTheCacheIsBounded() async throws {
        let pieceLength = 256 << 10
        let fixture = TorrentFixture.single("once.bin", size: 6 * mebibyte + 10, pieceLength: pieceLength, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let limit = 4 * pieceLength
        let leecher = try TestClient { _ in } environment: {
            $0.tracker = FakeTracker.peers { [port] }
            $0.writeCacheLimit = limit
        }
        let log = EventLog(leecher.client.start(try await leecher.job(fixture, seedPolicy: .forever), resume: false))
        let session = try #require(leecher.client.session(leecher.client.activeIDs[0]))
        var most = 0
        await eventually {
            most = max(most, leecher.client.writeCache.total)
            return log.finished != nil
        }
        #expect(most > 0 && most <= limit)
        #expect(await session.content?.storage.writeCalls == fixture.pieceCount)
        await eventually { leecher.client.writeCache.total == 0 }
        #expect(WriteCache.limit == 64 << 20)

        // What is read for uploads stays bounded too.
        let reader = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        await EventLog(reader.client.start(try await reader.job(fixture), resume: false)).finish()
        let cached = await seeder.client.session(seeder.client.activeIDs[0])?.content?.storage.cachedChunks
        #expect((cached ?? 0) > 0 && (cached ?? .max) <= TorrentStorage.maximumCachedChunks)
        for client in [leecher, reader, seeder] { await client.client.shutDown() }
    }

    @Test func theWriteCacheIsSharedByAllTorrents() {
        let cache = WriteCache(limit: 100)
        let (a, b) = (UUID(), UUID())
        _ = cache.take(a) { limit in
            #expect(limit == 100)
            return (nil, 80)
        }
        _ = cache.take(b) { limit in
            #expect(limit == 20)
            return (nil, 30)  // Its first piece, which it may always have.
        }
        _ = cache.take(a) { limit in
            #expect(limit == 70)
            return (nil, 80)
        }
        #expect(cache.total == 110)
        cache.report(a, 0)
        _ = cache.take(b) { limit in
            #expect(limit == 100)
            return (nil, 0)
        }
        #expect(cache.total == 0)
    }

    @Test func T69_atMostFourWakeUpsASecondForAnIdleTorrent() async throws {
        let manual = ManualClock()
        let clock = CountingClock(manual)
        let fixtures = (0..<3).map { TorrentFixture.single("idle\($0).bin", size: 40_000, seed: $0 + 1, pieceLength: 16_384, trackers: nowhere) }
        let client = try TestClient(clock: clock) { $0.torrentEncryption = .off } environment: { $0.tracker = FakeTracker { _, _ in AnnounceResponse(interval: 1_800, peers: []) } }
        for fixture in fixtures { _ = client.client.start(try await client.seedJob(fixture), resume: true) }
        let ids = client.client.activeIDs
        await eventually { for id in ids where await client.client.torrentSnapshot(id)?.phase != .seeding { return false }; return true }
        let port = try #require(client.client.portStatus.listening)
        var peers: [ScriptedPeer] = []
        for (index, fixture) in fixtures.enumerated() {
            for number in 0..<3 {
                let peer = ScriptedPeer.connect(toPort: port)
                try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-idle\(index)\(number)aaaaaa"))
                peers.append(peer)
            }
        }
        for id in ids { await eventually { await client.client.session(id)?.readyPorts.count == 3 } }
        func pass(_ seconds: Int) async {
            for _ in 0..<(seconds * 4) {
                await manual.advance(by: .milliseconds(250))
                // Until they are all asleep again.
                await eventually { manual.sleeperCount >= ids.count }
            }
        }
        await pass(15)
        let before = clock.sleeps.load(ordering: .relaxed)
        await pass(60)
        let count = clock.sleeps.load(ordering: .relaxed) - before
        #expect(count > 0 && count <= 60 * 4 * ids.count + 10, "\(count)")
        for peer in peers { peer.close() }
        async let end: Void = client.client.shutDown()
        for _ in 0..<5 { await manual.advance(by: .seconds(1)) }
        await end
    }

    /// Hashing and saving hold up nothing: the session answers while both go on elsewhere.
    @Test func T69_hashingAndSavingAreNotOnTheNetworkQueue() async throws {
        let labels = Mutex<Set<String>>([])
        await HashQueue.run { labels.withLock { _ = $0.insert(String(cString: __dispatch_queue_get_label(nil))) } }
        #expect(labels.withLock { $0 } == ["local.macdm.torrent.hash"])
        let fixture = TorrentFixture.single("q.bin", size: mebibyte, trackers: nowhere)
        let client = try TestClient()
        let seeding = try await client.seed(fixture)
        let session = try #require(client.client.session(seeding.job.id))
        let storage = try #require(await session.content?.storage)
        #expect(storage.queue !== session.queue && storage.queue !== HashQueue.shared)
        await client.client.shutDown()
    }
}

private struct Usage {
    var processor: Double
    var footprint: UInt64
    var wakeUps: UInt64

    static func now() -> Usage {
        var usage = rusage_info_v4()
        withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        var timebase = mach_timebase_info()
        mach_timebase_info(&timebase)
        let time = Double(usage.ri_user_time + usage.ri_system_time) * Double(timebase.numer) / Double(timebase.denom) / 1e9
        return Usage(processor: time, footprint: usage.ri_phys_footprint, wakeUps: usage.ri_pkg_idle_wkups + usage.ri_interrupt_wkups)
    }

    static var load: String {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        return loads.map { String(format: "%.1f", $0) }.joined(separator: " ")
    }
}

private func bench(_ text: String) {
    print("BENCH load \(Usage.load): \(text)")
    fflush(stdout)
}
private func milliseconds(_ duration: Duration) -> String { String(format: "%.2f ms", duration.seconds * 1_000) }

private let nowhere = [["http://127.0.0.1:9/a"]]
private let benchSize = Int64(ProcessInfo.processInfo.environment["MACDM_TORRENT_BENCH"] ?? "")

@Suite(.serialized, .tags(.slow), .enabled(if: benchSize != nil)) struct BenchTests {
    @Test func T69_transferAndRecheck() async throws {
        let size = (benchSize ?? 1_024) * mebibyte
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let source = try sparseFile(seeder.downloads, size)
        for version in [TorrentMetaVersion.v1, .v2, .hybrid] {
            let start = ContinuousClock.now
            let before = Usage.now()
            let torrent = try await TorrentCreator.create(TorrentRecipe(source: source, version: version, pieceLength: 4 << 20, trackers: nowhere))
            let seconds = (ContinuousClock.now - start).seconds
            bench("create \(version): \(Int(Double(size >> 20) / seconds)) MiB/s, \(Usage.now().processor - before.processor) s of processor time")
            if version == .hybrid { break }
            let seeding = try await job(seeder, torrent, at: source)
            _ = seeder.client.start(seeding, resume: true)
            await eventually { await seeder.client.torrentSnapshot(seeding.id)?.phase == .seeding }
            let port = try #require(seeder.client.portStatus.listening)
            let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
            let download = try await job(leecher, torrent)
            let log = EventLog(leecher.client.start(download, resume: false))
            let began = ContinuousClock.now
            let used = Usage.now()
            await eventually(within: .seconds(600)) { log.finished != nil }
            try #require(log.finished != nil)
            let took = (ContinuousClock.now - began).seconds
            bench("transfer \(version): \(Int(Double(size >> 20) / took)) MiB/s, \(Usage.now().processor - used.processor) s of processor time for both ends, footprint \(Usage.now().footprint >> 20) MiB")
            await eventually { await leecher.client.torrentSnapshot(download.id)?.phase == .seeding }
            let session = try #require(leecher.client.session(download.id))
            let path = leecher.downloads.appending(path: "zeros.bin.macdmpart")
            let file = [path, leecher.downloads.appending(path: "zeros.bin")].first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
            try dropFromMemory(try #require(file))
            let checked = Usage.now()
            let time = await ContinuousClock().measure { await session.recheck() }
            #expect(await session.content?.picker.isComplete == true)
            bench("recheck \(version), from the disk: \(Int(Double(size >> 20) / time.seconds)) MiB/s, \(Usage.now().processor - checked.processor) s of processor time")
            await leecher.client.shutDown()
            await seeder.client.pause(seeding.id)
        }
        await seeder.client.shutDown()
    }

    @Test func T69_twoHundredPeers() async throws {
        let folder = try TemporaryDirectory()
        let source = try sparseFile(folder.url, 1 << 30)
        let torrent = try await TorrentCreator.create(TorrentRecipe(source: source, version: .v1, pieceLength: 1 << 20, trackers: nowhere))
        let zeros = Data(count: 16_384)
        let metainfo = try Metainfo(torrentFile: torrent.data)
        let peers = try await IdleSeeds.start(200, metainfo, block: zeros)
        let leecher = try TestClient { $0.torrentMaxPeersPerTorrent = 200; $0.torrentMaxPeersTotal = 400; $0.torrentEncryption = .off } environment: {
            $0.tracker = FakeTracker.peers { peers.ports }
        }
        await leecher.client.setLimits(global: 20 << 20, perJob: [:])
        let download = try await job(leecher, torrent)
        _ = leecher.client.start(download, resume: false)
        let session = try #require(leecher.client.session(download.id))
        await eventually { await session.readyPorts.count == 200 }
        try await Task.sleep(for: .seconds(3))
        let (start, before) = (ContinuousClock.now, Usage.now())
        let received = await leecher.client.torrentStatistics().session.downloadedBytes
        try await Task.sleep(for: .seconds(15))
        let (seconds, after) = ((ContinuousClock.now - start).seconds, Usage.now())
        let rate = Double(await leecher.client.torrentStatistics().session.downloadedBytes - received) / seconds / 1_048_576
        bench("200 peers: \(String(format: "%.1f", rate)) MiB/s, \(Int((after.processor - before.processor) / seconds * 100))% of one core with the scripted peers, footprint \(after.footprint >> 20) MiB, connected \(await session.readyPorts.count)")
        await leecher.client.shutDown()
        peers.stop()
    }

    @Test func T69_fiftyIdleTorrents() async throws {
        let counted = CountingRealClock()
        let client = try TestClient(clock: counted) { $0.torrentMaxPeersTotal = 2_000; $0.torrentEncryption = .off } environment: {
            $0.tracker = FakeTracker { _, _ in AnnounceResponse(interval: 1_800, peers: []) }
        }
        let fixtures = (0..<50).map { TorrentFixture.single("idle\($0).bin", size: 40_000, seed: $0 + 1, pieceLength: 16_384, trackers: nowhere) }
        for fixture in fixtures { try await client.seed(fixture) }
        let port = try #require(client.client.portStatus.listening)
        var peers: [ScriptedPeer] = []
        for (index, fixture) in fixtures.enumerated() {
            for number in 0..<20 {
                let peer = ScriptedPeer.connect(toPort: port)
                try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-\(1_000 + index)\(1_000 + number)aaaa"))
                peers.append(peer)
                // The listener takes ten a second, so that a flood cannot keep it busy.
                if peers.count % 8 == 0 { try await Task.sleep(for: .milliseconds(1_100)) }
                // Whoever says nothing for two minutes is let go.
                if peers.count % 200 == 0 { for peer in peers { try await peer.send(Data(count: 4)) } }
            }
        }
        var connected = 0
        for id in client.client.activeIDs { connected += await client.client.session(id)?.readyPorts.count ?? 0 }
        let clock = counted.sleeps.load(ordering: .relaxed)
        let (start, before) = (ContinuousClock.now, Usage.now())
        try await Task.sleep(for: .seconds(20))
        let sleeps = counted.sleeps.load(ordering: .relaxed) - clock
        let (seconds, after) = ((ContinuousClock.now - start).seconds, Usage.now())
        bench("50 idle torrents, \(connected) peers: \(String(format: "%.2f", Double(after.wakeUps - before.wakeUps) / seconds / 50)) processor wake-ups and \(String(format: "%.2f", Double(sleeps) / seconds / 50)) timers a second for each, \(String(format: "%.1f", (after.processor - before.processor) / seconds * 100))% of one core, footprint \(after.footprint >> 20) MiB")
        for peer in peers { peer.close() }
        await client.client.shutDown()
    }

    @Test func T69_largeTorrents() async throws {
        let client = try TestClient()
        for (name, files, pieces, length) in [("100,000 files", 100_000, 2_000, Int64(1 << 20)), ("50,000 pieces", 1, 50_000, 1 << 18), ("both", 100_000, 50_000, 1 << 18)] {
            let data = largeMetainfo(files: files, pieces: pieces, pieceLength: length)
            var preview: TorrentPreview?
            let before = Usage.now()
            let time = try await ContinuousClock().measure { preview = try await client.client.inspect(.file(data)) }
            let used = Usage.now().processor - before.processor
            #expect(preview?.state.files.count == files && preview?.state.pieceCount == pieces)
            #expect(time < .seconds(2))
            bench("\(name): parsed, stored and listed in \(milliseconds(time)), \(milliseconds(.seconds(used))) of processor time, \(data.count >> 10) KiB")
        }
        await client.client.shutDown()
    }

    @Test func T69_savingFiftyThousandPieces() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let source = try sparseFile(client.downloads, 50_000 << 14)
        let torrent = try await TorrentCreator.create(TorrentRecipe(source: source, version: .v1, pieceLength: 1 << 14))
        let seeding = try await job(client, torrent, at: source)
        _ = client.client.start(seeding, resume: true)
        await eventually { await client.client.torrentSnapshot(seeding.id)?.phase == .seeding }
        let session = try #require(client.client.session(seeding.id))
        let files = TorrentFiles(paths: client.folder.paths)
        var (onQueue, elsewhere, whole) = ([Duration](), [Duration](), [Duration]())
        for _ in 0..<20 {
            onQueue.append(await session.measureRecord())
            let record = try #require(await session.record())
            elsewhere.append(try ContinuousClock().measure { try files.saveResume(record, for: InfoHash(v1: try #require(Digest20(hex: record.infoHash)))) })
            whole.append(await ContinuousClock().measure { await session.checkpoint() })
        }
        func middle(_ list: [Duration]) -> String { milliseconds(list.sorted()[list.count / 2]) + " (most \(milliseconds(list.max() ?? .zero)))" }
        bench("resume data, 50,000 pieces: \(middle(onQueue)) on the session's queue, \(middle(elsewhere)) to write it, \(middle(whole)) for a checkpoint with the files")
        await client.client.shutDown()
    }

    @Test func T69_choosingPieces() throws {
        let geometry = PieceGeometry(try Metainfo(torrentFile: largeMetainfo(files: 1, pieces: 50_000, pieceLength: 1 << 18)))
        var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 50_000), priorities: Array(repeating: 0, count: 50_000), cacheLimit: .max)
        let all = Bitfield(count: 50_000, filled: true)
        picker.addSource(all)
        let before = Usage.now()
        for _ in 0..<200 { _ = picker.pick(for: 1, have: all, count: 16) }
        bench("choosing a piece among 50,000: \(milliseconds(.seconds((Usage.now().processor - before.processor) / 200))) of processor time")
    }
}

extension TorrentSession {
    func measureRecord() -> Duration { ContinuousClock().measure { _ = record() } }
}



/// Many seeds in one place, as cheap as they can be: every block is the same.
private final class IdleSeeds: Sendable {
    let ports: [UInt16]
    private let listeners: [NWListener]

    init(_ listeners: [NWListener]) {
        self.listeners = listeners
        ports = listeners.compactMap { $0.port?.rawValue }
    }

    func stop() { for listener in listeners { listener.cancel() } }

    static func start(_ count: Int, _ metainfo: Metainfo, block: Data) async throws -> IdleSeeds {
        let queue = DispatchQueue(label: "test.seeds")
        var listeners: [NWListener] = []
        let hash = metainfo.infoHash.wireHashes[0].bytes
        var bits = Data(repeating: 0xFF, count: (metainfo.pieceCount + 7) / 8)
        if metainfo.pieceCount % 8 != 0 { bits[bits.count - 1] = UInt8(truncatingIfNeeded: 0xFF00 >> (metainfo.pieceCount % 8)) }
        for number in 0..<count {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            let listener = try NWListener(using: parameters)
            let greeting = ScriptedPeer.handshake(infoHash: hash, peerID: "-XX0001-\(100_000 + number)aaaaaa", reserved: [UInt8](repeating: 0, count: 8))
                + ScriptedPeer.frame(5, bits) + ScriptedPeer.frame(1)
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 68, maximumLength: 68) { data, _, _, _ in
                    guard data?.count == 68 else { return connection.cancel() }
                    connection.send(content: greeting, completion: .idempotent)
                    Self.answer(connection, block, Data())
                }
            }
            let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
            listener.stateUpdateHandler = { continuation.yield($0) }
            listener.start(queue: queue)
            for await state in states { if case .ready = state { break } }
            listeners.append(listener)
        }
        return IdleSeeds(listeners)
    }

    private static func answer(_ connection: NWConnection, _ block: Data, _ rest: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isOver, error in
            guard let data, error == nil, !isOver else { return connection.cancel() }
            var bytes = [UInt8](rest + data)[...]
            var answers = Data()
            while bytes.count >= 4 {
                let length = bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard bytes.count >= 4 + length else { break }
                let message = bytes.dropFirst(4).prefix(length)
                bytes = bytes.dropFirst(4 + length)
                guard message.first == 6, length == 13 else { continue }
                let wanted = message.suffix(4).reduce(0) { $0 << 8 | Int($1) }
                answers += ScriptedPeer.frame(7, Data(message.dropFirst().prefix(8)) + block.prefix(wanted))
            }
            if !answers.isEmpty { connection.send(content: answers, completion: .idempotent) }
            answer(connection, block, Data(bytes))
        }
    }
}
