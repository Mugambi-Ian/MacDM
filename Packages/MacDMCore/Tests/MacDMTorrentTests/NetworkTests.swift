import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

private let nowhere = [["http://127.0.0.1:9/a"]]

/// Memory of this process as Activity Monitor counts it.
private func footprint() -> Int64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
}

@Test func T16_messageParserFuzz() throws {
    let block = BlockRequest(piece: 3, offset: 16_384, length: 16_384)
    let messages: [PeerMessage] = [
        .keepAlive, .choke, .unchoke, .interested, .notInterested, .have(7), .bitfield(Data([1, 2])), .request(block), .cancel(block),
        .piece(index: 1, offset: 0, data: Data(repeating: 9, count: 16_384)), .port(6_881), .extended(id: 0, payload: Data("de".utf8)), .unknown(77),
    ]
    let wire = messages.map(\.encoded).reduce(Data(), +)
    var random = SeededGenerator(state: 16)
    // In pieces of any size, the same messages come out.
    for _ in 0..<50 {
        var parser = PeerMessageParser()
        var rest = wire
        var result: [PeerMessage] = []
        while !rest.isEmpty {
            let count = Int.random(in: 1...3_000, using: &random)
            parser.append(Data(rest.prefix(count)))
            rest = Data(rest.dropFirst(count))
            result += try parser.messages()
        }
        #expect(result == messages && parser.bufferedBytes == 0)
    }
    for _ in 0..<20_000 {
        var bytes = [UInt8](wire.prefix(120))
        for _ in 0...Int.random(in: 0..<6, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: .min ... .max, using: &random) }
        var parser = PeerMessageParser()
        parser.append(Data(bytes))
        _ = try? parser.messages()
        _ = PeerHandshake(Data(bytes.prefix(68)))
        _ = ExtensionHandshake(Data(bytes))
    }

    func rejects(_ data: Data) -> Bool {
        var parser = PeerMessageParser()
        parser.append(data)
        return (try? parser.messages()) == nil
    }
    // Refused on the header alone, before the body is waited for.
    #expect(rejects(Data([0xFF, 0xFF, 0xFF, 0xFF])))
    #expect(rejects(Data([0, 0, 0x40, 0x0A, 7])) && !rejects(Data([0, 0, 0x40, 0x09, 7])))
    #expect(rejects(Data([0, 0x10, 0, 0, 5])) && !rejects(Data([0, 0x0F, 0xFF, 0xFC, 20])))
    #expect(rejects(Data([0, 0, 0, 61, 99])) && !rejects(Data([0, 0, 0, 60, 99])))
    for id: UInt8 in 0...9 where id != 5 { #expect(rejects(ScriptedPeer.frame(id, Data(count: 5))), "\(id)") }
}

@Suite(.serialized) struct NetworkTests {
    private static let peerID = "-XX0001-hostilehosti"

    /// A client that seeds, on a clock that only the test moves.
    private func victim(_ fixture: TorrentFixture, _ configure: (inout Settings) -> Void = { _ in }) async throws -> (TestClient, ManualClock, UInt16, Job) {
        let clock = ManualClock()
        let client = try TestClient(clock: clock, configure) { $0.tracker = FakeTracker.peers { [] } }
        let (job, _) = try await client.seed(fixture)
        return (client, clock, try #require(client.client.portStatus.listening), job)
    }

    private func greet(_ port: UInt16, _ fixture: TorrentFixture) async throws -> ScriptedPeer {
        let peer = ScriptedPeer.connect(toPort: port)
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: Self.peerID))
        #expect(try await peer.receive(exactly: 68).count == 68)
        return peer
    }

    @Test func T16_messagesThatEndTheConnection() async throws {
        let fixture = TorrentFixture.single("t16.bin", size: 10 * 16_384, pieceLength: 16_384, trackers: nowhere)
        let (client, clock, port, job) = try await victim(fixture)
        func block(_ piece: UInt32, _ offset: UInt32, _ length: UInt32) -> Data { [piece, offset, length].map(ScriptedPeer.word).reduce(Data(), +) }
        let cases: [(String, Data)] = [
            ("huge length", Data(repeating: 0xFF, count: 4)),
            ("oversize piece", ScriptedPeer.word(16_394) + Data([7])),
            ("oversize bitfield", ScriptedPeer.word(1 << 20) + Data([5])),
            ("oversize unknown", ScriptedPeer.word(61) + Data([200])),
            ("have out of range", ScriptedPeer.frame(4, ScriptedPeer.word(10))),
            ("have far out of range", ScriptedPeer.frame(4, ScriptedPeer.word(.max))),
            ("bitfield with spare bits", ScriptedPeer.frame(5, Data([0xFF, 0xFF]))),
            ("short bitfield", ScriptedPeer.frame(5, Data([0xFF]))),
            ("two bitfields", ScriptedPeer.frame(5, Data([0x80, 0])) + ScriptedPeer.frame(5, Data([0x80, 0]))),
            ("request out of range", ScriptedPeer.frame(6, block(10, 0, 16_384))),
            ("request past the end", ScriptedPeer.frame(6, block(9, 1, 16_384))),
            ("request with overflow", ScriptedPeer.frame(6, block(.max, .max, .max))),
            ("empty request", ScriptedPeer.frame(6, block(0, 0, 0))),
            ("piece out of range", ScriptedPeer.frame(7, ScriptedPeer.word(77) + ScriptedPeer.word(0) + Data(count: 100))),
            ("extension without a dictionary", ScriptedPeer.frame(20, Data([0]) + Data("garbage".utf8))),
            ("requests while choked", (0..<1_001).map { _ in ScriptedPeer.frame(6, block(0, 0, 16_384)) }.reduce(Data(), +)),
            ("garbage", Data(repeating: 0x9C, count: 5_000)),
        ]
        for (name, bytes) in cases {
            let peer = try await greet(port, fixture)
            try? await peer.send(bytes)
            #expect(await peer.waitForClose(within: .seconds(10)), "\(name)")
            await eventually { await client.client.torrentSnapshot(job.id)?.peersConnected == 0 }
            // The listener takes 10 a second.
            await clock.advance(by: .seconds(1))
        }
        // Anything else could be the start of an encryption handshake, which is given up at 628 bytes.
        for (name, bytes) in [("not a handshake", Data(repeating: 0x47, count: 700)), ("unknown torrent", ScriptedPeer.handshake(infoHash: Data(count: 20), peerID: Self.peerID))] {
            let peer = ScriptedPeer.connect(toPort: port)
            try await peer.send(bytes)
            #expect(await peer.waitForClose(within: .seconds(10)), "\(name)")
        }
        #expect(client.client.connectionCount == 0)
        #expect(await client.client.torrentSnapshot(job.id)?.phase == .seeding)
        await client.client.shutDown()
    }

    @Test func T16_slowHandshakeAndSilence() async throws {
        let fixture = TorrentFixture.single("t16s.bin", size: 100_000, trackers: nowhere)
        let (client, clock, port, job) = try await victim(fixture)
        let slow = ScriptedPeer.connect(toPort: port)
        try await slow.send(Data([19]) + Data("BitTorrent".utf8))
        let talker = try await greet(port, fixture)
        await eventually { await client.client.torrentSnapshot(job.id)?.peersConnected == 1 }
        async let isClosed = slow.waitForClose(within: .seconds(10))
        await clock.advance(by: .seconds(9))
        #expect(client.client.connectionCount == 1)
        await clock.advance(by: .seconds(1))
        #expect(await isClosed)

        // Nothing for 4 minutes.
        async let isGone = talker.waitForClose(within: .seconds(10))
        await clock.advance(by: .seconds(220))
        #expect(await client.client.torrentSnapshot(job.id)?.peersConnected == 1)
        await clock.advance(by: .seconds(21))
        // The session's next tick may not have been waiting yet.
        await eventually {
            await clock.advance(by: .milliseconds(250))
            return await client.client.torrentSnapshot(job.id)?.peersConnected == 0
        }
        #expect(await isGone)
        await client.client.shutDown()
    }

    @Test func T16_connectionFloodIsLimited() async throws {
        let fixture = TorrentFixture.single("t16c.bin", size: 100_000, trackers: nowhere)
        let (client, _, port, job) = try await victim(fixture)
        // The clock stands still, so all of them fall into one second.
        let peers = (0..<25).map { _ in ScriptedPeer.connect(toPort: port) }
        let accepted = await withTaskGroup(of: Bool.self) { group in
            for (index, peer) in peers.enumerated() {
                group.addTask {
                    let id = "-XX0001-" + String(format: "%012d", index)
                    try? await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: id))
                    return (try? await peer.receive(exactly: 68)) != nil
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(accepted == 10)
        #expect(await client.client.torrentSnapshot(job.id)?.peersConnected == 10)
        await client.client.shutDown()
    }

    @Test func T16_requestFloodKeepsMemoryStable() async throws {
        let fixture = TorrentFixture.single("t16m.bin", size: 32 * mebibyte, pieceLength: 1 << 20, trackers: nowhere)
        let (client, _, port, job) = try await victim(fixture)
        let session = try #require(client.client.session(job.id))
        let before = footprint()
        // 900 requests for 128 KiB each, 112 MiB in all, and nothing read.
        let greedy = try await greet(port, fixture)
        try await greedy.send(ScriptedPeer.frame(2))
        await eventually { await session.firstUpload?.isUnchoked == true }
        for index in 0..<900 {
            let words = [UInt32(index % 32), UInt32(index / 32 % 8 * 131_072), 131_072 - UInt32(index / 256)]
            try await greedy.send(ScriptedPeer.frame(6, words.map(ScriptedPeer.word).reduce(Data(), +)))
        }
        await eventually { await (session.firstUpload?.waiting ?? 0) > 200 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await (session.firstUpload?.inFlight ?? .max) <= 640 * 1024)
        #expect(await session.sessionUploaded < 16 * mebibyte)
        // Of the whole process: what other tests take at the same time comes and goes.
        await eventually { footprint() - before < 100 * mebibyte }

        // More than may ever wait: thrown out.
        for index in 0..<400 {
            let words = [UInt32(index % 32), UInt32(index), 1_000]
            try? await greedy.send(ScriptedPeer.frame(6, words.map(ScriptedPeer.word).reduce(Data(), +)))
        }
        await eventually { await client.client.torrentSnapshot(job.id)?.peersConnected == 0 }
        await client.client.shutDown()
    }

    @Test func T16_unrequestedBlocksAreNotTaken() async throws {
        let fixture = TorrentFixture.single("t16u.bin", size: mebibyte, trackers: nowhere)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading }
        let peer = try await greet(try #require(client.client.portStatus.listening), fixture)
        let block = ScriptedPeer.frame(7, ScriptedPeer.word(0) + ScriptedPeer.word(0) + fixture.data(offset: 0, length: 16_384))
        for _ in 0..<501 { try? await peer.send(block) }
        #expect(await peer.waitForClose(within: .seconds(10)))
        #expect(await client.client.session(job.id)?.sessionDownloaded == 0)
        #expect(log.progress.allSatisfy { $0.received == 0 })
        await client.client.shutDown()
    }

    @Test func leechersFeedEachOther() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("swarm.bin", size: 12 * mebibyte, trackers: [[tracker.httpURL], [tracker.udpURL]])
        let seeder = try TestClient { $0.torrentUploadLimit = 4 << 20 }
        let (seedJob, _) = try await seeder.seed(fixture)
        let leechers = try (0..<3).map { _ in try TestClient() }
        var logs: [EventLog] = []
        for leecher in leechers { logs.append(EventLog(leecher.client.start(try await leecher.job(fixture, seedPolicy: .forever), resume: false))) }
        // Those that asked the tracker first were not told about the later ones, but are called by them.
        for log in logs {
            let finished = try #require(await log.finish())
            #expect(fixture.matches(URL(filePath: finished.partPath)))
        }
        let uploaded = await seeder.client.torrentSnapshot(seedJob.id)?.uploadedBytes ?? 0
        #expect(uploaded < fixture.totalLength * 3 * 9 / 10, "The leechers traded nothing: \(uploaded)")
        for client in leechers + [seeder] { await client.client.shutDown() }
    }

    // MARK: Ports

    @Test func aBusyPortIsReportedAndDownloadsGoOn() async throws {
        let fixture = TorrentFixture.single("port.bin", size: mebibyte, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { $0.torrentPort = Int(port) } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(log.events.contains { if case .warning(.media(let text)) = $0 { text == EngineError.portInUse(Int(port)).message() } else { false } })
        #expect(leecher.client.portStatus.listening == nil && leecher.client.portStatus.announced == port)
        await leecher.client.shutDown()
        await seeder.client.shutDown()

        // The port was used a moment ago; a restarted client gets it back.
        let again = try TestClient(folder: seeder.folder) { $0.torrentPort = Int(port) } environment: { $0.tracker = FakeTracker.peers { [] } }
        try await again.seed(fixture)
        #expect(again.client.portStatus.listening == port)
        await again.changeSettings { $0.torrentListenEnabled = false }
        #expect(again.client.portStatus.listening == nil)
        await again.client.shutDown()
    }

    @Test func datagramsGoToTheirHandler() async throws {
        final class Handler: DatagramHandler {
            let first: UInt8
            let received = Mutex<[(Data, PeerAddress)]>([])
            init(_ first: UInt8) { self.first = first }
            func accepts(_ packet: Data) -> Bool { packet.first == first }
            func receive(_ packet: Data, from address: PeerAddress) { received.withLock { $0.append((packet, address)) } }
        }
        let policy = NetworkPolicy.loopback { LoopbackGuard.allows(host: $0) }
        let (a, b) = (UDPPort(policy: policy), UDPPort(policy: policy))
        let (dht, other, sender) = (Handler(1), Handler(2), Handler(0))
        let port = try await a.register(dht, port: 0)
        #expect(try await a.register(other, port: 0) == port)
        let from = try await b.register(sender, port: 0)
        let target = try #require(PeerAddress(host: "127.0.0.1", port: port))
        for byte: UInt8 in [1, 2, 3] { #expect(await b.send(Data([byte, 9]), to: target)) }
        await eventually { dht.received.withLock(\.count) == 1 && other.received.withLock(\.count) == 1 }
        #expect(other.received.withLock { $0.first?.1.port } == from)
        await #expect(throws: POSIXError.self) { try await UDPPort(policy: policy).register(sender, port: port) }
        await a.unregister(dht)
        #expect(await a.port == port)
        await a.unregister(other)
        #expect(await a.port == nil)
        await b.unregister(sender)
    }

    @Test func nothingLeavesThisMac() async throws {
        let refused = NetworkPolicy.loopback { ["127.0.0.1"].contains($0) }
        let outside = try #require(PeerAddress(host: "192.0.2.1", port: 80))
        #expect(TCPConnector(policy: refused, queue: .main).stream(to: outside) == nil)
        final class Sink: DatagramHandler {
            func accepts(_ packet: Data) -> Bool { true }
            func receive(_ packet: Data, from address: PeerAddress) {}
        }
        let (port, sink) = (UDPPort(policy: refused), Sink())
        try await port.register(sink, port: 0)
        #expect(await port.send(Data([1]), to: outside) == false)
        await port.unregister(sink)
        let client = TrackerClient(session: { _ in }, policy: refused, time: .make(ContinuousClock()), userAgent: "x")
        for address in ["http://192.0.2.1/a", "udp://192.0.2.1:80", "http://tracker.invalid/a"] {
            await #expect(throws: TrackerError("The tracker's address is not allowed.")) { try await client.announce(self.request, to: address) }
        }
        let inside = try #require(PeerAddress(host: "127.0.0.1", port: 80))
        #expect(NetworkPolicy.live.allowsPeer(outside) && !NetworkPolicy.live.allowsPeer(inside))
    }

    // MARK: Trackers

    private let request = AnnounceRequest(infoHash: Digest20(Data(0..<20))!, peerID: .random(), port: 4_000, uploaded: 1, downloaded: 2, left: 3,
                                          event: .started, key: 0xAB)

    private func client(_ clock: any Clock<Duration> = ContinuousClock()) -> TrackerClient {
        TrackerClient(session: { LoopbackGuard.install(in: $0) }, policy: .loopback { LoopbackGuard.allows(host: $0) }, time: .make(clock), userAgent: "x")
    }

    @Test func trackerAnswers() async throws {
        let tracker = try await TorrentTracker.start(["--extra-peer", "127.0.0.1:99", "--interval", "77", "--min-interval", "66"])
        let http = try await client().announce(request, to: tracker.httpURL + "?passkey=a%2Fb")
        #expect(http.interval == 77 && http.minimumInterval == 66 && http.peers.map(\.port) == [99] && http.leechers == 1 && http.seeds == 0)
        let udp = try await client().announce(request, to: tracker.udpURL + "/announce")
        #expect(udp.interval == 77 && udp.peers.map(\.port) == [99])
        let redirected = try await client().announce(request, to: tracker.httpURL.replacingOccurrences(of: "/announce", with: "/redirect/2"))
        #expect(redirected.interval == 77)
        let entries = tracker.announces()
        #expect(entries.count == 3)
        #expect(entries[0].query?.hasPrefix("passkey=a%2Fb&info_hash=%00%01") == true)
        #expect(entries.allSatisfy { $0.infoHash == request.infoHash.hex && $0.port == 4_000 && $0.left == 3 && $0.uploaded == 1 && $0.downloaded == 2 && $0.key == "000000AB" && $0.event == "started" })

        let dictionary = try await TorrentTracker.start(["--extra-peer", "127.0.0.1:98", "--dictionary"])
        #expect(try await client().announce(request, to: dictionary.httpURL).peers.map(\.port) == [98])
    }

    @Test func trackerFailuresNeverShowTheAddress() async throws {
        let refusing = try await TorrentTracker.start(["--failure", "torrent not registered"])
        for address in [refusing.httpURL + "?passkey=SECRET", refusing.udpURL] {
            await #expect(throws: TrackerError("torrent not registered")) { try await client().announce(request, to: address) }
        }
        let quoting = try await TorrentTracker.start(["--failure", "bad http://t.test/SECRET"])
        await #expect(throws: TrackerError("The tracker refused the request.")) { try await client().announce(request, to: quoting.httpURL) }
        let broken = try await TorrentTracker.start(["--status", "503"])
        await #expect(throws: TrackerError("The tracker answered with error 503.")) { try await client().announce(request, to: broken.httpURL) }
        for address in ["http://127.0.0.1:1/SECRET", "udp://127.0.0.1", "ftp://127.0.0.1/SECRET", "SECRET"] {
            await #expect("\(address)") { try await client().announce(request, to: address) } throws: { !"\($0)".contains("SECRET") && $0 is TrackerError }
        }

        // The same in what the details popover shows.
        let fixture = TorrentFixture.single("k.bin", size: 1_000, trackers: [[refusing.httpURL + "?passkey=SECRET"]])
        let leecher = try TestClient()
        let job = try await leecher.job(fixture)
        _ = leecher.client.start(job, resume: false)
        await eventually { if case .failed? = await leecher.client.torrentSnapshot(job.id)?.trackers.first?.status { true } else { false } }
        let snapshot = try #require(await leecher.client.torrentSnapshot(job.id))
        #expect(!"\(snapshot)".contains("SECRET") && snapshot.trackers.first?.host == "127.0.0.1")
        await leecher.client.shutDown()
    }

    @Test func T20_udpRetransmission() async throws {
        let clock = ManualClock()
        let lossy = try await TorrentTracker.start(["--drop", "2"])
        let answer = Task { try await client(clock).announce(request, to: lossy.udpURL) }
        for wait in [15, 30] {
            await eventually { clock.sleeperCount == 1 }
            await clock.advance(by: .seconds(wait))
        }
        #expect(try await answer.value.interval == 1800)

        let silent = try await TorrentTracker.start(["--silent"])
        let start = clock.now
        let failure = Task { try await client(clock).announce(request, to: silent.udpURL) }
        for wait in [15, 30, 60, 120] {
            await eventually { clock.sleeperCount == 1 }
            await clock.advance(by: .seconds(wait))
        }
        await #expect(throws: TrackerError("The tracker did not answer in time.")) { try await failure.value }
        #expect(start.duration(to: clock.now) == .seconds(225))
    }

    @Test func T20_sessionBacksOffWhenItsTrackerFails() async throws {
        let clock = ManualClock()
        let tracker = FakeTracker(clock: clock) { _, _ in throw TrackerError("down") }
        let client = try TestClient(clock: clock) { _ in } environment: { $0.tracker = tracker }
        let job = try await client.job(.single("b.bin", size: 1_000, trackers: nowhere))
        _ = client.client.start(job, resume: false)
        await eventually { tracker.all.count == 1 }
        for minutes in [1, 2, 5, 15, 30, 30] {
            let count = tracker.all.count
            await eventually { if case .failed? = await client.client.torrentSnapshot(job.id)?.trackers.first?.status { true } else { false } }
            let due = try #require(tracker.all.last?.at) + .seconds(minutes * 60)
            await clock.advance(by: due - .seconds(1) - clock.now.offset)
            await eventually { clock.sleeperCount > 0 }
            #expect(tracker.all.count == count)
            await eventually {
                // Up to the next tick, wherever that is.
                await clock.advance(by: .milliseconds(250))
                return tracker.all.count == count + 1
            }
            #expect(try #require(tracker.all.last?.at) >= due)
        }
        #expect(tracker.all.allSatisfy { $0.request.event == .started })
        await client.client.shutDown()
    }

    // MARK: Seams for magnet links, the DHT and peer exchange

    /// Sends the whole `info` in one message. Not the real protocol, but the same hooks.
    private final class FakeFetcher: MetadataFetching {
        let name = "ut_metadata"
        func begin(_ infoHash: InfoHash, _ host: ExtensionHost) {}
        func handshakeFields(_ host: ExtensionHost) -> [String: Bencode] { host.rawInfo.map { ["metadata_size": .integer(Int64($0.count))] } ?? [:] }
        func peerReady(_ peer: SourceID, _ handshake: ExtensionHandshake, _ host: ExtensionHost) {
            if host.rawInfo == nil, handshake.fields["metadata_size"] != nil { host.send(Data("?".utf8), extension: name, to: peer) }
        }
        func receive(_ payload: Data, from peer: SourceID, _ host: ExtensionHost) -> Bool {
            if payload == Data("?".utf8) { return host.rawInfo.map { host.send($0, extension: name, to: peer) } ?? true }
            return host.metadataArrived(payload)
        }
    }

    private final class FakeExchange: PeerExtension {
        let name = "ut_pex"
        let isForbiddenForPrivateTorrents = true
        func peerReady(_ peer: SourceID, _ handshake: ExtensionHandshake, _ host: ExtensionHost) {}
        func receive(_ payload: Data, from peer: SourceID, _ host: ExtensionHost) -> Bool { true }
    }

    private final class FakeSource: PeerSourcing {
        let kind = PeerOrigin.dht
        let port: UInt16
        var nodePort: UInt16? { port }
        let log = Mutex<[String]>([])
        init(_ port: UInt16) { self.port = port }
        func start(_ infoHash: InfoHash, port: @escaping @Sendable () -> UInt16?, found: @escaping @Sendable ([PeerAddress]) -> Void) {
            log.withLock { $0.append("start \(infoHash.hex)") }
            found([PeerAddress(host: "127.0.0.1", port: self.port)!])
        }
        func stop(_ infoHash: InfoHash) { log.withLock { $0.append("stop \(infoHash.hex)") } }
        func nodeOffered(_ address: PeerAddress) {}
    }

    private func magnetJob(_ client: TestClient, _ fixture: TorrentFixture) async throws -> Job {
        let preview = try await client.client.inspect(.magnet("magnet:?xt=urn:btih:\(fixture.infoHashHex)&dn=named"))
        #expect(!preview.state.metadataComplete && preview.totalBytes == nil && preview.name == "named")
        var state = preview.state
        state.seedPolicy = .stopWhenComplete
        return Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
                   destinationDirectory: client.downloads.path(percentEncoded: false), status: .running, torrent: state)
    }

    @Test func magnetCompletesThroughTheSeams() async throws {
        let fixture = TorrentFixture.multiple("from magnet", [.init(["a"], size: 700_000, seed: 1), .init(["b"], size: 9, seed: 2)], trackers: nowhere)
        let seeder = try TestClient { _ in } environment: {
            $0.metadataFetcher = { FakeFetcher() }
            $0.tracker = FakeTracker.peers { [] }
        }
        try await seeder.seed(fixture)
        let source = FakeSource(try #require(seeder.client.portStatus.listening))
        let leecher = try TestClient { _ in } environment: {
            $0.metadataFetcher = { FakeFetcher() }
            $0.peerSources = [source]
            $0.tracker = FakeTracker.peers { [] }
        }
        let job = try await magnetJob(leecher, fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        #expect(finished.partPath.hasSuffix("/from magnet") && fixture.matches(URL(filePath: finished.partPath)))
        #expect(log.lastState?.metadataComplete == true && log.lastState?.files.count == 2)
        let stored = try #require(TorrentFiles(paths: leecher.folder.paths).loadMetainfo(InfoHash(v1: Digest20(fixture.infoHash)!)))
        #expect(try Metainfo(torrentFile: stored).infoHash.hex == fixture.infoHashHex)
        await eventually { source.log.withLock(\.count) == 2 }
        #expect(source.log.withLock { $0 } == ["start \(fixture.infoHashHex)", "stop \(fixture.infoHashHex)"])
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func magnetWithoutAFetcherSaysSo() async throws {
        let client = try TestClient { _ in } environment: { $0.metadataFetcher = nil }
        let log = EventLog(client.client.start(try await magnetJob(client, .single("m", size: 10)), resume: false))
        await eventually { log.isOver }
        #expect(log.failure == .metadataTimeout)
        #expect(log.events.contains { if case .warning(.media(let text)) = $0 { text.contains("not available yet") } else { false } })
        await client.client.shutDown()
    }

    @Test(arguments: [false, true]) func privateTorrentsUseTrackersOnly(isPrivate: Bool) async throws {
        let fixture = TorrentFixture.single("p", size: 100_000, trackers: nowhere, isPrivate: isPrivate)
        let source = FakeSource(9)
        let client = try TestClient { _ in } environment: {
            $0.extensions = [{ FakeExchange() }]
            $0.peerSources = [source]
            $0.tracker = FakeTracker.peers { [] }
        }
        try await client.seed(fixture)
        let peer = ScriptedPeer.connect(toPort: try #require(client.client.portStatus.listening))
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: Self.peerID, reserved: [0, 0, 0, 0, 0, 0x10, 0, 1]))
        _ = try await peer.receive(exactly: 68)
        var ids: [UInt8] = []
        var handshake = Data()
        while handshake.isEmpty {
            guard let message = try await peer.receiveMessage() else { continue }
            ids.append(message.id)
            if message.id == 20 { handshake = Data(message.payload.dropFirst()) }
        }
        if !isPrivate {
            let next = try await peer.receiveMessage()
            #expect(next?.id == 9)
        }
        let parsed = try #require(ExtensionHandshake(handshake))
        #expect(parsed.messages.keys.contains("ut_pex") == !isPrivate)
        #expect(parsed.port == client.client.portStatus.listening)
        #expect(source.log.withLock(\.isEmpty) == isPrivate)
        await client.client.shutDown()
    }

    // MARK: Client

    @Test func startIsRefusedWhenItCannotWork() async throws {
        let fixture = TorrentFixture.single("r", size: 1_000, trackers: nowhere)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        func failure(_ job: Job) async -> EngineError? {
            let log = EventLog(client.client.start(job, resume: false))
            await eventually { log.isOver }
            return log.failure
        }
        #expect(await failure(try await client.job(fixture) { $0.torrent?.files[0].wanted = false })?.code == "invalidTorrent")
        #expect(await failure(try await client.job(fixture) { $0.destinationDirectory += "/missing" })?.code == "destinationMissing")
        #expect(await failure(Job(kind: .torrent, name: "x", sources: [], destinationDirectory: "/"))?.code == "invalidTorrent")
        let job = try await client.job(fixture)
        _ = client.client.start(job, resume: false)
        #expect(await failure(job) == .jobAlreadyRunning)
        #expect(await failure(try await client.job(fixture)) == .jobAlreadyRunning)
        await client.client.shutDown()
        #expect(await failure(job) == .jobAlreadyRunning)
    }

    @Test func seedingEndsWhenTheFilesAreGone() async throws {
        let fixture = TorrentFixture.single("gone.bin", size: 100_000, trackers: nowhere)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let job = try await client.seedJob(fixture)
        try FileManager.default.removeItem(atPath: try #require(job.finalPath))
        let log = EventLog(client.client.start(job, resume: true))
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.filesMissing) && log.failure == nil)
        #expect(log.events.contains { if case .warning = $0 { true } else { false } })
        await client.client.shutDown()
    }

    /// Run by hand: MACDM_TORRENT_BENCH=<MiB> swift test -c release --filter throughput
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDM_TORRENT_BENCH"] != nil), arguments: [TorrentEncryption.off, .require])
    func throughput(encryption: TorrentEncryption) async throws {
        let size = Int64(ProcessInfo.processInfo.environment["MACDM_TORRENT_BENCH"] ?? "") ?? 256
        let fixture = TorrentFixture.single("bench.bin", size: size * mebibyte, pieceLength: 1 << 20, trackers: nowhere)
        let seeder = try TestClient { $0.torrentEncryption = encryption }
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { $0.torrentEncryption = encryption } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await leecher.job(fixture)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let before = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        let start = ContinuousClock.now
        _ = try #require(await EventLog(leecher.client.start(job, resume: false)).finish(within: .seconds(300)))
        let seconds = (ContinuousClock.now - start).seconds
        getrusage(RUSAGE_SELF, &usage)
        let processor = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6 - before
        print("BENCH \(encryption): \(size) MiB in \(seconds) s: \(Double(size) / seconds) MiB/s, \(processor) s of processor time, both ends")
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }
}
