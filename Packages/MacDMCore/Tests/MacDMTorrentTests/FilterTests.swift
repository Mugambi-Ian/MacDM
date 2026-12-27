import Foundation
import MacDMModels
import MacDMQueue
import MacDMStore
import MacDMEngine
import MacDMTestSupport
import Synchronization
import Testing
import zlib
@testable import MacDMTorrent

// The blocklist and the bans of the session (spec/13 section 20.15). T66.

private func gzip(_ data: Data) -> Data {
    var stream = z_stream()
    precondition(deflateInit2_(&stream, 9, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
    defer { deflateEnd(&stream) }
    var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(data.count))))
    let count = data.withUnsafeBytes { input in
        output.withUnsafeMutableBufferPointer { target in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(input.count)
            stream.next_out = target.baseAddress
            stream.avail_out = uInt(target.count)
            precondition(deflate(&stream, Z_FINISH) == Z_STREAM_END)
            return target.count - Int(stream.avail_out)
        }
    }
    return Data(output[..<count])
}

private func ip(_ text: String) -> PeerAddress { PeerAddress(host: text, port: 1)! }

@Suite struct BlocklistTests {
    private static let text = """
    \u{FEFF}# a comment
    ; another
    // and one more
    Some name: with - signs:1.2.3.4-1.2.3.9\r
    zeros:010.000.000.001-010.000.000.003
    5.6.7.0/24
      9.9.9.9
    named:77.0.0.0/8
    v6 list:2001:db8::1-2001:db8::ff
    2001:db9::/32
    mapped:::ffff:8.8.8.8-::ffff:8.8.8.9
    backwards:4.4.4.4-4.4.4.3
    nonsense
    1.2.3.256
    1.2.3.4/33
    mixed:1.1.1.1-::2

    """

    @Test func T66_everyFormatIsRead() throws {
        for data in [Data(Self.text.utf8), gzip(Data(Self.text.utf8)), gzip(Data(Self.text.prefix(120).utf8)) + gzip(Data(Self.text.dropFirst(120).utf8)) + Data(count: 100)] {
            let list = try IPBlocklist(data)
            #expect(list.rangeCount == 8 && list.ignoredLines == 5)
            for inside in ["1.2.3.4", "1.2.3.9", "10.0.0.2", "5.6.7.0", "5.6.7.255", "9.9.9.9", "77.200.1.1", "2001:db8::80", "2001:db9:1::", "8.8.8.8", "::ffff:8.8.8.9"] {
                #expect(list.contains(ip(inside)), "\(inside)")
            }
            for outside in ["1.2.3.3", "1.2.3.10", "10.0.0.4", "8.0.0.1", "5.6.8.0", "9.9.9.8", "2001:db8::100", "2001:dba::", "4.4.4.4", "1.1.1.1"] {
                #expect(!list.contains(ip(outside)), "\(outside)")
            }
        }
    }

    @Test func rangesAreMergedAndTheWholeInternetFits() throws {
        let list = try IPBlocklist(Data("a:1.0.0.0-1.0.0.9\nb:1.0.0.5-1.0.0.7\nc:1.0.0.10-1.0.0.20\nd:0.0.0.0-0.0.0.0\ne:255.255.255.255-255.255.255.255\n".utf8))
        #expect(list.tableSize == 3 && list.contains(ip("1.0.0.20")) && list.contains(ip("255.255.255.255")) && list.contains(ip("0.0.0.0")))
        let all = try IPBlocklist(Data("0.0.0.0/0\n::/0\n1.2.3.4".utf8))
        #expect(all.tableSize == 2 && all.contains(ip("200.1.1.1")) && all.contains(ip("fe80::1")))
    }

    @Test func T66_hostileFilesAreRefused() throws {
        #expect(throws: BlocklistError.noRanges) { try IPBlocklist(Data()) }
        #expect(throws: BlocklistError.noRanges) { try IPBlocklist(Data("<html>not found</html>".utf8)) }
        #expect(throws: BlocklistError.damaged) { try IPBlocklist(Data([0x1F, 0x8B, 8, 0])) }
        #expect(throws: BlocklistError.damaged) { try IPBlocklist(gzip(Data("1.2.3.4\n".utf8)).dropLast(9)) }
        // A line without an end, and one that is too long.
        #expect(try IPBlocklist(Data(String(repeating: "x", count: 5_000).utf8) + Data(":1.2.3.4-1.2.3.5\n1.1.1.1".utf8)).rangeCount == 1)
        // A small file that would fill the memory.
        let bomb = gzip(Data(count: 32 << 20))
        #expect(bomb.count < 100_000)
        #expect(throws: BlocklistError.tooLarge) { try IPBlocklist.gunzip(bomb, limit: 1 << 20) }
        #expect(throws: BlocklistError.tooLarge) { try IPBlocklist(Data(count: IPBlocklist.maximumFile + 1)) }
    }

    @Test @Simulation func T66_noInputCrashesTheReader() {
        var random = SplitMix(seed: 66)
        let seeds = [Data(Self.text.utf8), gzip(Data(Self.text.utf8))]
        for _ in 0..<20_000 {
            var data = seeds[Int.random(in: 0...1, using: &random)]
            for _ in 0..<Int.random(in: 1...8, using: &random) where !data.isEmpty {
                let index = Int.random(in: 0..<data.count, using: &random)
                switch Int.random(in: 0...2, using: &random) {
                case 0: data[index] = UInt8.random(in: .min ... .max, using: &random)
                case 1: data.remove(at: index)
                default: data = Data(data.prefix(index + 1))
                }
            }
            if let list = try? IPBlocklist(data) { _ = list.contains(ip("1.2.3.4")) || list.contains(ip("2001:db8::1")) }
        }
    }

    @Test @Simulation func T66_halfAMillionRangesAndNoMore() throws {
        var text = [UInt8]()
        text.reserveCapacity(24 << 20)
        for index in 0..<IPBlocklist.maximumRanges {
            let start = UInt32(truncatingIfNeeded: index) &* 8_191 &+ 16_777_216
            func dotted(_ value: UInt32) -> String { "\(value >> 24).\(value >> 16 & 255).\(value >> 8 & 255).\(value & 255)" }
            text += Array("range \(index):\(dotted(start))-\(dotted(start + 99))\n".utf8)
        }
        let clock = ContinuousClock()
        var list: IPBlocklist?
        let time = try clock.measure { list = try IPBlocklist(Data(text)) }
        #expect(list?.rangeCount == 500_000 && (list?.tableSize ?? 0) > 400_000)
        #expect(list?.contains(ip("1.0.0.50")) == true && list?.contains(ip("1.0.0.150")) == false)
        // A figure for the report: the limit of one second is for a release build.
        print("blocklist: 500,000 ranges, \(text.count >> 20) MiB, read in \(time)")
        #if !DEBUG
        if ProcessInfo.processInfo.environment["MACDM_TORRENT_BENCH"] != nil { #expect(time < .seconds(1)) }
        #endif
        text += Array("1.2.3.4\n".utf8)
        #expect(throws: BlocklistError.tooManyRanges) { try IPBlocklist(Data(text)) }
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite(.serialized) struct FilterNetworkTests {
    private func file(_ folder: TemporaryDirectory, _ text: String) throws -> URL {
        let url = folder.url.appending(path: UUID().uuidString)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// The list from the last launch may still be being read when the owner imports another.
    @Test func anImportIsOverWhenItReturns() async throws {
        let folder = try TemporaryDirectory()
        let keeper = { BlocklistKeeper(paths: folder.paths, time: .make(ContinuousClock()), now: { .now }, fetch: nil, isEnabled: true) {} }
        let large = (0..<100_000).map { "\($0 >> 16 + 1).\($0 >> 8 & 255).\($0 & 255).7" }.joined(separator: "\n")
        try await keeper().importList(try file(folder, large))
        let second = keeper()
        async let loaded: Void = second.apply(isEnabled: true, address: "")
        await eventually { await second.status.isBusy || !second.blocks(PeerAddress(host: "9.9.9.9", port: 1)!) }
        try await second.importList(try file(folder, "1.2.3.4\n"))
        let status = await second.status
        #expect(!status.isBusy && status.rangeCount == 1)
        await loaded
        #expect(await second.status.rangeCount == 1 && second.blocks(PeerAddress(host: "1.2.3.4", port: 1)!))
        #expect(!second.blocks(PeerAddress(host: "1.2.3.7", port: 1)!))
        #expect(await !second.status.isBusy)
    }

    /// Nobody can say whom a damaged list blocks, so it blocks everybody until the owner has decided.
    @Test func T66_aStoredListThatCannotBeReadLetsNobodyIn() async throws {
        let folder = try TemporaryDirectory()
        let fixture = TorrentFixture.single("t66d.bin", size: 100_000, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let list = folder.paths.dataDirectory.appending(path: "blocklist.dat")
        let good = try file(folder, "1.2.3.4\n")

        enum Way: CaseIterable { case newList, removed, switchedOff, lost }
        for way in Way.allCases {
            let first = try TestClient(folder: folder) { $0.torrentBlocklistEnabled = true }
            try await first.client.importBlocklist(good)
            await first.client.shutDown()
            if way == .lost { try FileManager.default.removeItem(at: list) } else { try Data([0x1F, 0x8B, 8, 0]).write(to: list) }

            let announces = Atomic(0), uses = Mutex<Set<NetworkUse>>([])
            let client = try TestClient(folder: folder) { $0.torrentBlocklistEnabled = true } environment: {
                $0.tracker = FakeTracker { _, _ in
                    announces.wrappingAdd(1, ordering: .relaxed)
                    return AnnounceResponse(interval: 1_800, peers: [PeerAddress(host: "127.0.0.1", port: port)!])
                }
                $0.network.observe = { use in uses.withLock { _ = $0.insert(use) } }
            }
            let error: BlocklistError = way == .lost ? .cannotRead : .damaged
            await eventually { await client.client.blocklistStatus().lastError == error }
            #expect(await client.client.blocklistStatus().refusesEverybody)
            let job = try await client.job(fixture)
            let log = EventLog(client.client.start(job, resume: false))
            await eventually { announces.load(ordering: .relaxed) > 0 }
            try await Task.sleep(for: .milliseconds(300))
            #expect(uses.withLock { !$0.contains { "\($0)".contains("\(port)") } } && log.finished == nil)

            switch way {
            case .newList, .lost: try await client.client.importBlocklist(good)
            case .removed: await client.client.removeBlocklist()
            case .switchedOff: await client.changeSettings { $0.torrentBlocklistEnabled = false }
            }
            let status = await client.client.blocklistStatus()
            #expect(!status.refusesEverybody && status.lastError == nil)
            // What the tracker said meanwhile was kept: it is not asked again.
            #expect(await log.finish() != nil, "\(way)")
            // Started, completed, stopped.
            #expect(announces.load(ordering: .relaxed) <= 3)
            await client.client.shutDown()
            try FileManager.default.removeItem(at: folder.paths.defaultDownloadDirectory)
        }
        await seeder.client.shutDown()
    }

    /// This Mac has two addresses that need no setting up: 127.0.0.1 and ::1. The second is blocked.
    @Test func T66_nothingGoesToOrComesFromABlockedAddress() async throws {
        let folder = try TemporaryDirectory()
        let fixture = TorrentFixture.single("t66.bin", size: 3 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let seeding = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)

        let uses = Mutex<Set<NetworkUse>>([])
        let leecher = try TestClient { $0.torrentBlocklistEnabled = true; $0.torrentUTPEnabled = true } environment: {
            $0.tracker = FakeTracker { _, _ in AnnounceResponse(interval: 1_800, peers: [PeerAddress(host: "::1", port: port)!]) }
            $0.network.observe = { use in uses.withLock { _ = $0.insert(use) } }
        }
        try await leecher.client.importBlocklist(try file(folder, "this Mac:::1-::1\nx:127.0.0.2-127.255.255.255\n"))
        let status = await leecher.client.blocklistStatus()
        #expect(status.rangeCount == 2 && status.lastError == nil && status.updatedAt != nil && !status.isBusy)
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await leecher.client.torrentSnapshot(job.id)?.phase == .downloading }

        // From it: the seeder calls, first from the blocked address.
        let own = try #require(leecher.client.portStatus.listening)
        let other = try #require(seeder.client.session(seeding.job.id))
        await other.addPeers([PeerAddress(host: "::1", port: own)!], .tracker)
        await session.addPeers([PeerAddress(host: "::1", port: port)!], .tracker)
        await eventually { await (other.known[PeerAddress(host: "::1", port: own)!]?.failures ?? 0) > 0 }
        #expect(await session.peerPorts.isEmpty)
        #expect(!uses.withLock { $0.contains { if case .connection("::1", _) = $0 { true } else { $0 == .datagram } } })
        #expect(await leecher.client.torrentSnapshot(job.id)?.downloadedBytes == 0)

        // The other address is not blocked.
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: port)!], .tracker)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T66_aNewListClosesConnectionsAndSurvivesARestart() async throws {
        let folder = try TemporaryDirectory()
        let fixture = TorrentFixture.single("t66b.bin", size: 8 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let place = try TemporaryDirectory()
        func client() throws -> TestClient { try TestClient(folder: place) { $0.torrentBlocklistEnabled = true } environment: { $0.tracker = FakeTracker.peers { [port] } } }
        let leecher = try client()
        let job = try await leecher.job(fixture) { $0.speedLimit = 100_000 }
        _ = leecher.client.start(job, resume: false)
        let session = try #require(leecher.client.session(job.id))
        await eventually { await !session.readyPorts.isEmpty }
        try await leecher.client.importBlocklist(try file(folder, "127.0.0.0/8\n"))
        await eventually { await session.peerPorts.isEmpty }
        // A list that is no good changes nothing.
        await #expect(throws: BlocklistError.noRanges) { try await leecher.client.importBlocklist(try file(folder, "hello")) }
        #expect(await leecher.client.blocklistStatus().rangeCount == 1)
        await leecher.client.shutDown()

        let again = try client()
        let log = EventLog(again.client.start(job, resume: true))
        let second = try #require(again.client.session(job.id))
        await eventually { await again.client.torrentSnapshot(job.id)?.phase == .downloading }
        await second.addPeers([PeerAddress(host: "127.0.0.1", port: port)!], .tracker)
        await eventually { await second.known.isEmpty }
        #expect(await second.peerPorts.isEmpty)
        // Turned off, the peers are let in.
        await again.changeSettings { $0.torrentBlocklistEnabled = false }
        await again.client.setLimits(global: nil, perJob: [:])
        await second.addPeers([PeerAddress(host: "127.0.0.1", port: port)!], .tracker)
        await log.finish()
        await again.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T66_theListIsFetchedOnceAWeek() async throws {
        let server = try await RangeServer.start()
        try gzip(Data("a:5.5.5.0-5.5.5.9\n".utf8)).write(to: server.staticDirectory.appending(path: "list.gz"))
        let url = "http://127.0.0.1:\(server.port)/static/list.gz"
        let engine = DownloadEngine(environment: EngineEnvironment(
            resumeStore: MemoryResumeStore(), secrets: MemorySecretStore(), hostProfiles: MemoryHostProfileStore(), settings: { EngineSettings(Settings()) },
            sessionFactory: SessionFactory { configuration, delegate, queue in
                LoopbackGuard.install(in: configuration)
                return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
            }))
        let clock = ManualClock()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let fetches = Mutex(0)
        let client = try TestClient(clock: clock) { $0.torrentBlocklistEnabled = true; $0.torrentBlocklistURL = url } environment: {
            $0.date = { start + clock.now.offset.seconds }
            $0.fetchBlocklist = { url, limit in
                fetches.withLock { $0 += 1 }
                return try await EngineBlocklists(engine: engine).fetch(url, limit: limit)
            }
        }
        await eventually { await client.client.blocklistStatus().rangeCount == 1 }
        #expect(client.client.blocklist.blocks(ip("5.5.5.5")))
        #expect(fetches.withLock { $0 } == 1)
        try Data("a:5.5.5.0-5.5.5.9\nb:6.6.6.6-6.6.6.6\n".utf8).write(to: server.staticDirectory.appending(path: "list.gz"))
        for _ in 0..<6 {
            await clock.advance(by: .seconds(24 * 3_600))
            await settle()
        }
        #expect(fetches.withLock { $0 } == 1)
        await eventually {
            await clock.advance(by: .seconds(3_600))
            return await client.client.blocklistStatus().rangeCount == 2
        }
        #expect(fetches.withLock { $0 } == 2)
        // Gone: the list in use stays, and the owner is told without the address.
        try FileManager.default.removeItem(at: server.staticDirectory.appending(path: "list.gz"))
        await #expect(throws: BlocklistError.notReachable) { try await client.client.refreshBlocklist() }
        let status = await client.client.blocklistStatus()
        #expect(status.rangeCount == 2 && status.lastError == .notReachable && !BlocklistError.notReachable.message.contains("127"))
        #expect(client.client.blocklist.blocks(ip("6.6.6.6")))
        await client.client.removeBlocklist()
        #expect(!client.client.blocklist.blocks(ip("6.6.6.6")))
        await client.client.shutDown()
    }

    @Test func T66_bannedPeersAreShownAndLetInAgain() async throws {
        let fixture = TorrentFixture.single("ban.bin", size: 4 * mebibyte, pieceLength: 128 * 1024, trackers: [["http://127.0.0.1:9/a"]])
        let lies = Atomic(true)
        let peer = try await ScriptedSeeder.start(fixture) { offset, length in
            var data = fixture.data(offset: offset, length: length)
            if lies.load(ordering: .relaxed) { data[data.startIndex] ^= 0xFF }
            return data
        }
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [peer.port] } }
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { await !leecher.client.bannedPeers().isEmpty }
        #expect(await leecher.client.bannedPeers().map(\.address) == ["127.0.0.1:\(peer.port)"])
        let session = try #require(leecher.client.session(job.id))
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: peer.port)!], .tracker)
        #expect(await session.known.isEmpty)
        lies.store(false, ordering: .relaxed)
        // What it sent before is still being found out.
        await eventually { await session.content?.picker.isSettling == false }
        await leecher.client.unban("127.0.0.1:\(peer.port)")
        #expect(await leecher.client.bannedPeers().isEmpty)
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: peer.port)!], .tracker)
        await log.finish()
        await leecher.client.shutDown()
    }
}

private func settle() async { for _ in 0..<50 { await Task.yield() } }
