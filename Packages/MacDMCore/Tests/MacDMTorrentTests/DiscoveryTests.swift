import CryptoKit
import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

/// A DHT node with a real socket on loopback and no torrent client around it.
final class LoopbackNode: Sendable {
    let service: DHTService
    let udp: UDPPort
    private let folder: TemporaryDirectory
    let anchor = InfoHash(v1: Digest20(sha1: Data(UUID().uuidString.utf8)))

    init(routers: [UInt16], hosts: [String] = ["127.0.0.1"], clock: any Clock<Duration> = ContinuousClock()) async throws {
        folder = try TemporaryDirectory()
        let policy = NetworkPolicy.loopback { LoopbackGuard.allows(host: $0) }
        udp = UDPPort(policy: policy)
        var configuration = DHTConfiguration()
        configuration.routers = routers.flatMap { port in hosts.map { DHTRouter(host: $0, port: port) } }
        service = DHTService(configuration: configuration, policy: policy, time: .make(clock), udp: udp,
                             file: folder.url.appending(path: "dht.dat"), isEnabled: true, port: 0)
        // It runs only while something needs it.
        service.start(anchor, port: { nil }, found: { _ in })
        await eventually { self.service.nodePort != nil }
    }

    var port: UInt16 { service.nodePort ?? 0 }

    /// The first of them knows nobody; the others start from it.
    static func network(_ count: Int, hosts: [String] = ["127.0.0.1"]) async throws -> [LoopbackNode] {
        var nodes: [LoopbackNode] = []
        for _ in 0..<count { nodes.append(try await LoopbackNode(routers: nodes.first.map { [$0.port] } ?? [], hosts: hosts)) }
        return nodes
    }

    func stop() async { await service.shutDown() }
}

extension DHTService {
    var node: DHTNode? { nodes[.ipv4] }
    var goodNodes: Int { node?.table.goodCount(.zero) ?? 0 }
    var goodIPv6Nodes: Int { nodes[.ipv6]?.table.goodCount(.zero) ?? 0 }
    var nodeID: NodeID? { node?.id }
    var isRunning: Bool { node != nil }
    func holds(_ hash: NodeID) -> Bool { node?.store.peers(for: hash, limit: 1, with: PeerAddress(host: "127.0.0.1", port: 1)!, .zero).isEmpty == false }
}

extension TorrentSession {
    var strikeCounts: [UInt16: Int] { Dictionary(uniqueKeysWithValues: strikes.map { ($0.key.port, $0.value) }) }
    var bannedPorts: Set<UInt16> { Set(banned.map(\.port)) }
    func origin(ofPort port: UInt16) -> PeerOrigin? { known.first { $0.key.port == port }?.value.origin }
    func hints(ofPort port: UInt16) -> PeerExchangeFlags? { known.first { $0.key.port == port }?.value.hints }

    /// Gives messages to an extension as if the only peer had sent them. Returns how many were accepted.
    func feed(_ name: String, _ messages: [Data]) -> Int {
        guard let host, let handler = handlers.first(where: { $0.name == name }), let peer = peers.keys.first else { return -1 }
        var accepted = 0
        for message in messages {
            strikes = [:]
            if handler.receive(message, from: peer, host) { accepted += 1 }
        }
        return accepted
    }
}

/// The `info` of a torrent whose content nobody has. Metadata of any size without hashing gigabytes.
private struct Metadata {
    let info: Data
    let hash: Data
    var hex: String { hash.map { String(format: "%02x", $0) }.joined() }

    init(pieces: Int, isPrivate: Bool = false) {
        var generator = SeededGenerator(state: UInt64(pieces))
        let hashes = Data((0..<(pieces * 20)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        info = Data("d6:lengthi\(pieces * 16_384)e4:name4:big!12:piece lengthi16384e6:pieces\(hashes.count):".utf8) + hashes
            + Data((isPrivate ? "7:privatei1ee" : "e").utf8)
        hash = Data(Insecure.SHA1.hash(data: info))
    }

    /// As long as the real one, but wrong in every piece.
    var forged: Data { Data(info.map { $0 ^ 0xFF }) }
}

func magnetJob(_ client: TestClient, _ hex: String, peers: [UInt16] = [], trackers: [String] = []) async throws -> Job {
    let extra = peers.map { "&x.pe=127.0.0.1:\($0)" } + trackers.map { "&tr=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") }
    let preview = try await client.client.inspect(.magnet("magnet:?xt=urn:btih:\(hex)" + extra.joined()))
    var state = preview.state
    state.seedPolicy = .stopWhenComplete
    return Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
               destinationDirectory: client.downloads.path(percentEncoded: false), status: .running, torrent: state)
}

let noTracker: @Sendable (inout TorrentEnvironment) -> Void = { $0.tracker = FakeTracker.peers { [] } }

private func withDHT(_ routers: [UInt16]) -> (inout TorrentEnvironment) -> Void {
    { environment in
        environment.tracker = FakeTracker.peers { [] }
        environment.dht?.routers = routers.map { DHTRouter(host: "127.0.0.1", port: $0) }
    }
}

/// Waits until the DHT knows a peer. Whoever looks before that looks again only later.
private func isAnnounced(_ fixture: TorrentFixture, to nodes: [LoopbackNode]) async {
    let hash = NodeID(Digest20(fixture.infoHash)!)
    await eventually {
        for node in nodes where await node.service.holds(hash) { return true }
        return false
    }
}

private func peerID(_ index: Int) -> String { "-XX0001-" + String(format: "%012d", index) }

@Suite(.serialized) struct DiscoveryTests {
    // MARK: Magnet links

    @Test func T11_magnetWithATracker() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.multiple("magnet", [.init(["a", "b"], size: 3 * mebibyte, seed: 1), .init(["c"], size: 77, seed: 2)],
                                              trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let leecher = try TestClient()
        let log = EventLog(leecher.client.start(try await magnetJob(leecher, fixture.infoHashHex, trackers: [tracker.httpURL]), resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(log.lastState?.metadataComplete == true && log.lastState?.files.count == 2 && log.lastState?.trackers == [[tracker.httpURL]])
        let stored = try #require(TorrentFiles(paths: leecher.folder.paths).loadMetainfo(InfoHash(v1: Digest20(fixture.infoHash)!)))
        let metainfo = try Metainfo(torrentFile: stored)
        #expect(metainfo.infoHash.hex == fixture.infoHashHex && metainfo.rawInfo == fixture.info)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T12_magnetThroughTheDHTAlone() async throws {
        let nodes = try await LoopbackNode.network(3)
        for node in nodes { await eventually { await node.service.goodNodes == 2 } }
        let routers = nodes.map(\.port)
        let fixture = TorrentFixture.single("dht.bin", size: 2 * mebibyte)
        let seeder = try TestClient({ $0.torrentDHTEnabled = true }, environment: withDHT(routers))
        try await seeder.seed(fixture)
        await isAnnounced(fixture, to: nodes)
        let leecher = try TestClient({ $0.torrentDHTEnabled = true }, environment: withDHT(routers))
        let job = try await magnetJob(leecher, fixture.infoHashHex)
        #expect(job.torrent?.trackers.isEmpty == true)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(log.progress.contains { $0.sources.contains { $0.host == "DHT" && $0.connections > 0 } })
        await leecher.client.shutDown()
        await seeder.client.shutDown()
        for node in nodes { await node.stop() }
    }

    @Test func metadataComesFromSeveralPeersAtOnce() async throws {
        let metadata = Metadata(pieces: 20_000)  // 25 pieces of metadata.
        var peers: [ScriptedMetadataPeer] = []
        for index in 0..<6 { peers.append(try await .start(infoHash: metadata.hash, peerID: peerID(index), .serves(metadata.info))) }
        let client = try TestClient(environment: noTracker)
        let log = EventLog(client.client.start(try await magnetJob(client, metadata.hex, peers: peers.map(\.port)), resume: false))
        await eventually { log.lastState?.metadataComplete == true }
        #expect(log.lastState?.pieceCount == 20_000)
        let asked = peers.map(\.requests)
        #expect(asked.filter { !$0.isEmpty }.count >= 2 && asked.filter { !$0.isEmpty }.count <= 4)
        #expect(Set(asked.joined()) == Set(0..<25))
        // Peers that were connected before are told that we have it now.
        await eventually { peers.contains { $0.handshakes.count == 2 && String(decoding: $0.handshakes[1], as: UTF8.self).contains("13:metadata_sizei\(metadata.info.count)e") } }
        await client.client.shutDown()
    }

    @Test func T13_wrongMetadataIsDiscarded() async throws {
        let fixture = TorrentFixture.single("t13.bin", size: 2 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let liar = try await ScriptedMetadataPeer.start(infoHash: fixture.infoHash, peerID: peerID(1), .serves(Data(fixture.info.map { $0 ^ 1 })))
        let seeder = try TestClient(environment: noTracker)
        try await seeder.seed(fixture)
        let honest = try #require(seeder.client.portStatus.listening)
        // The honest one is only known once the lie has been told.
        let ports = Mutex([liar.port])
        let clock = ManualClock()
        let leecher = try TestClient(clock: clock, environment: { $0.tracker = FakeTracker { _, _ in
            AnnounceResponse(interval: 60, peers: ports.withLock { $0 }.compactMap { PeerAddress(host: "127.0.0.1", port: $0) })
        } })
        let job = try await magnetJob(leecher, fixture.infoHashHex, trackers: ["http://127.0.0.1:9/a"])
        let log = EventLog(leecher.client.start(job, resume: false))
        func advance(until condition: () async -> Bool) async {
            await eventually {
                await clock.advance(by: .milliseconds(250))
                try? await Task.sleep(for: .milliseconds(5))
                return await condition()
            }
        }
        // The clock stands still while the answer is on its way: it must not be taken for silence.
        await advance { !liar.requests.isEmpty }
        await eventually { await leecher.client.session(job.id)?.strikeCounts == [liar.port: 1] }
        #expect(log.lastState == nil && TorrentFiles(paths: leecher.folder.paths).loadMetainfo(InfoHash(v1: Digest20(fixture.infoHash)!)) == nil)
        #expect(liar.requests == [0])
        ports.withLock { $0.append(honest) }
        await clock.advance(by: .seconds(60))
        await advance { log.isOver }
        let finished = try #require(log.finished)
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(liar.requests == [0], "A liar is not asked twice")
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    /// The lie is remembered with the address: a new connection to the liar does not clear it.
    @Test func aLiarIsNotAskedAgainAfterItComesBack() async throws {
        let fixture = TorrentFixture.single("back.bin", size: 2 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let liar = try await ScriptedMetadataPeer.start(infoHash: fixture.infoHash, peerID: peerID(1), .serves(Data(fixture.info.map { $0 ^ 1 })))
        let clock = ManualClock()
        let leecher = try TestClient(clock: clock, environment: { $0.tracker = FakeTracker { _, _ in
            AnnounceResponse(interval: 60, peers: [PeerAddress(host: "127.0.0.1", port: liar.port)].compactMap { $0 })
        } })
        let job = try await magnetJob(leecher, fixture.infoHashHex, trackers: ["http://127.0.0.1:9/a"])
        let log = EventLog(leecher.client.start(job, resume: false))
        func advance(until condition: () async -> Bool) async {
            await eventually {
                await clock.advance(by: .milliseconds(250))
                try? await Task.sleep(for: .milliseconds(5))
                return await condition()
            }
        }
        await advance { !liar.requests.isEmpty }
        await eventually { await leecher.client.session(job.id)?.strikeCounts == [liar.port: 1] }
        // It says nothing more, is left for its silence, and is called again.
        await eventually {
            await clock.advance(by: .seconds(5))
            try? await Task.sleep(for: .milliseconds(5))
            return liar.handshakes.count >= 2
        }
        var steps = 0
        await advance {
            steps += 1
            return steps >= 40
        }
        #expect(liar.requests == [0], "A liar is not asked twice")
        #expect(await leecher.client.session(job.id)?.strikeCounts == [liar.port: 1])
        #expect(log.lastState == nil)
        await leecher.client.shutDown()
    }

    @Test func T13_metadataIsFoundAmongLiars() async throws {
        let metadata = Metadata(pieces: 4_000)  // 5 pieces of metadata.
        var peers: [ScriptedMetadataPeer] = []
        for index in 0..<5 {
            // One that tells the truth, one that says something else about the size, and three liars.
            let behaviour = [ScriptedMetadataPeer.Behaviour.serves(metadata.info), .serves(Data("d4:name1:xe".utf8))]
            peers.append(try await .start(infoHash: metadata.hash, peerID: peerID(index), index < 2 ? behaviour[index] : .serves(metadata.forged)))
        }
        let client = try TestClient(environment: noTracker)
        let job = try await magnetJob(client, metadata.hex, peers: peers[2...].map(\.port))
        let log = EventLog(client.client.start(job, resume: false))
        let session = try #require(client.client.session(job.id))
        await eventually { await !session.strikeCounts.isEmpty }
        await session.addPeers(peers[..<2].compactMap { PeerAddress(host: "127.0.0.1", port: $0.port) }, .tracker)
        await eventually { log.lastState?.metadataComplete == true }
        let strikes = await session.strikeCounts
        #expect(strikes[peers[0].port, default: 0] <= 1, "At most the one for the mixed attempt")
        #expect(peers[2...].contains { strikes[$0.port, default: 0] > 0 })
        await client.client.shutDown()
    }

    @Test func aStallingAndARefusingPeerAreReplaced() async throws {
        let metadata = Metadata(pieces: 4_000)
        let clock = ManualClock()
        let silent = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(1), size: metadata.info.count, .silent)
        let refusing = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(2), size: metadata.info.count, .rejects)
        let client = try TestClient(clock: clock, environment: noTracker)
        let job = try await magnetJob(client, metadata.hex, peers: [silent.port, refusing.port])
        let log = EventLog(client.client.start(job, resume: false))
        func advance(_ step: Duration, until condition: () async -> Bool) async {
            await eventually {
                await clock.advance(by: step)
                try? await Task.sleep(for: .milliseconds(5))
                return await condition()
            }
        }
        await advance(.milliseconds(250)) { !silent.requests.isEmpty || !refusing.requests.isEmpty }
        // Both were called at the same moment. From here less than the time after which the silent one is
        // asked again, however long the other takes to connect.
        for _ in 0..<20 where silent.requests.isEmpty || refusing.requests.isEmpty { await clock.advance(by: .milliseconds(250)) }
        await eventually { !silent.requests.isEmpty && !refusing.requests.isEmpty }
        #expect(silent.requests.count <= 4 && refusing.requests.count <= 4)
        #expect(log.lastState == nil)
        let good = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(3), .serves(metadata.info))
        await client.client.session(job.id)?.addPeers([try #require(PeerAddress(host: "127.0.0.1", port: good.port))], .tracker)
        // What the silent one was asked for goes to the good one after a while.
        await advance(.milliseconds(250)) { log.lastState?.metadataComplete == true }
        #expect(Set(good.requests) == Set(0..<5))
        #expect(await client.client.session(job.id)?.strikeCounts.isEmpty == true)
        await client.client.shutDown()
    }

    /// Two peers agree on a false size and answer just often enough not to be given up.
    @Test func slowPeersDoNotKeepABetterOneWaiting() async throws {
        let metadata = Metadata(pieces: 4_000)
        let claimed = metadata.info.count - 1
        let clock = ManualClock()
        var slow: [ScriptedMetadataPeer] = []
        for index in 0..<2 { slow.append(try await .start(infoHash: metadata.hash, peerID: peerID(index), size: claimed, .silent)) }
        let client = try TestClient(clock: clock, environment: noTracker)
        let job = try await magnetJob(client, metadata.hex, peers: slow.map(\.port))
        let log = EventLog(client.client.start(job, resume: false))
        func advance(until condition: () async -> Bool) async {
            await eventually {
                await clock.advance(by: .milliseconds(250))
                try? await Task.sleep(for: .milliseconds(5))
                return await condition()
            }
        }
        await advance { slow.allSatisfy { !$0.requests.isEmpty } }
        let good = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(3), .serves(metadata.info))
        await client.client.session(job.id)?.addPeers([try #require(PeerAddress(host: "127.0.0.1", port: good.port))], .tracker)
        let start = clock.now
        var next = clock.now
        await advance {
            if clock.now >= next {
                next = clock.now.advanced(by: .seconds(4))
                for peer in slow {
                    guard let piece = peer.requests.first else { continue }
                    let answer = Data("d8:msg_typei1e5:piecei\(piece)ee".utf8) + Data(count: 16_384)
                    await peer.broadcast(ScriptedPeer.frame(20, Data([1]) + answer))
                }
            }
            return log.lastState?.metadataComplete == true
        }
        #expect(start.duration(to: clock.now) > .seconds(25) && start.duration(to: clock.now) < .seconds(60))
        await client.client.shutDown()
    }

    @Test func metadataOfAnImpossibleSizeIsNotAskedFor() async throws {
        let metadata = Metadata(pieces: 4)
        var peers: [ScriptedMetadataPeer] = []
        for (index, size) in [0, -5, 10 * 1024 * 1024 + 1, .max].enumerated() {
            peers.append(try await .start(infoHash: metadata.hash, peerID: peerID(index), size: size, .serves(metadata.info)))
        }
        // Says one size and sends another: disconnected with a strike.
        let short = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(9), size: metadata.info.count + 1, .serves(metadata.info))
        let client = try TestClient(environment: noTracker)
        let job = try await magnetJob(client, metadata.hex, peers: peers.map(\.port) + [short.port])
        _ = client.client.start(job, resume: false)
        await eventually { peers.allSatisfy { $0.connectionCount == 1 } && short.closedCount == 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(peers.allSatisfy { $0.requests.isEmpty } && short.requests == [0])
        #expect(await client.client.session(job.id)?.strikeCounts == [short.port: 1])
        await client.client.shutDown()
    }

    @Test(arguments: [false, true]) func magnetGivesUpAfterTenMinutes(hasPeer: Bool) async throws {
        let metadata = Metadata(pieces: 4)
        let clock = ManualClock()
        let silent = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(1), size: metadata.info.count, .silent)
        let client = try TestClient(clock: clock, environment: noTracker)
        // Port 9 refuses: an address, but nobody there.
        let job = try await magnetJob(client, metadata.hex, peers: [hasPeer ? silent.port : 9])
        let log = EventLog(client.client.start(job, resume: false))
        await eventually {
            await clock.advance(by: .milliseconds(250))
            try? await Task.sleep(for: .milliseconds(5))
            // Not only accepted: the client must have seen the handshake before the clock moves on.
            guard hasPeer else { return true }
            let known = await client.client.session(job.id)?.known
            return known?.values.contains(where: \.hasConnected) == true
        }
        await clock.advance(by: .seconds(590))
        #expect(!log.isOver)
        await eventually {
            await clock.advance(by: .seconds(1))
            return log.isOver
        }
        #expect(log.failure == (hasPeer ? .metadataTimeout : .noPeers))
        await client.client.shutDown()
    }

    @Test(arguments: [false, true]) func metadataIsServedExceptForPrivateTorrents(isPrivate: Bool) async throws {
        let fixture = TorrentFixture.single("serve.bin", size: 100 * 16_384, pieceLength: 16_384, trackers: [["http://127.0.0.1:9/a"]], isPrivate: isPrivate)
        let client = try TestClient(environment: noTracker)
        try await client.seed(fixture)
        let peer = ScriptedPeer.connect(toPort: try #require(client.client.portStatus.listening))
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: peerID(1)) + ScriptedMetadataPeer.extensionHandshake(metadataSize: nil))
        _ = try await peer.receive(exactly: 68)
        func next(_ id: UInt8) async throws -> Data {
            while true { if let message = try await peer.receiveMessage(), message.id == 20, message.payload.first == id { return Data(message.payload.dropFirst()) } }
        }
        let handshake = String(decoding: try await next(0), as: UTF8.self)
        #expect(handshake.contains("11:ut_metadata") == !isPrivate && handshake.contains("13:metadata_sizei\(fixture.info.count)e") == !isPrivate)
        #expect(handshake.contains("1:v9:MacDM 1.0"))
        func ask(_ piece: Int) async throws -> Data {
            try await peer.send(ScriptedPeer.frame(20, Data([1]) + Data("d8:msg_typei0e5:piecei\(piece)ee".utf8)))
            return try await next(ScriptedMetadataPeer.metadataID)
        }
        let reject = { (piece: Int) in Data("d8:msg_typei2e5:piecei\(piece)ee".utf8) }
        let first = try await ask(0)
        #expect(first == (isPrivate ? reject(0) : Data("d8:msg_typei1e5:piecei0e10:total_sizei\(fixture.info.count)ee".utf8) + fixture.info.prefix(16_384)))
        #expect(try await ask(1) == reject(1))
        #expect(try await ask(.max) == reject(.max))
        // Nobody needs it again and again.
        for _ in 0..<12 { _ = try await ask(0) }
        #expect(try await ask(0) == reject(0))
        for _ in 0..<1_100 { try? await peer.send(ScriptedPeer.frame(20, Data([1]) + Data("d8:msg_typei0e5:piecei0ee".utf8))) }
        #expect(await peer.waitForClose(within: .seconds(10)))
        await client.client.shutDown()
    }

    @Test func metadataMessageFuzz() async throws {
        let metadata = Metadata(pieces: 4_000)
        let peer = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(1), size: metadata.info.count, .silent)
        let client = try TestClient(environment: noTracker)
        let job = try await magnetJob(client, metadata.hex, peers: [peer.port])
        let log = EventLog(client.client.start(job, resume: false))
        await eventually { !peer.requests.isEmpty }
        let session = try #require(client.client.session(job.id))

        var random = SeededGenerator(state: 9)
        var messages: [Data] = []
        for _ in 0..<5_000 {
            let piece = [0, 1, 4, 5, -1, Int.max].randomElement(using: &random) ?? 0
            var bytes = [UInt8]("d8:msg_typei\(Int.random(in: -1...4, using: &random))e5:piecei\(piece)e10:total_sizei\([metadata.info.count, 0, -1, Int.max].randomElement(using: &random) ?? 0)ee".utf8)
            bytes += [UInt8](repeating: 7, count: [0, 1, 16_383, 16_384, 16_385].randomElement(using: &random) ?? 0)
            for _ in 0..<Int.random(in: 0..<3, using: &random) { bytes[Int.random(in: 0..<min(60, bytes.count), using: &random)] = .random(in: .min ... .max, using: &random) }
            messages.append(Data(bytes))
        }
        messages += [Data(), Data("de".utf8), Data("d8:msg_typei0ee".utf8), Data(repeating: UInt8(ascii: "l"), count: 60_000), Data(count: 1 << 20)]
        #expect(await session.feed("ut_metadata", messages) > 0)
        #expect(log.failure == nil && log.lastState == nil)
        #expect(await client.client.torrentSnapshot(job.id)?.phase == .gettingMetadata)
        await client.client.shutDown()
    }

    // MARK: Peer exchange

    @Test func T14_aThirdPeerIsLearnedThroughExchange() async throws {
        let fixture = TorrentFixture.single("t14.bin", size: 3 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient(environment: noTracker)
        try await seeder.seed(fixture)
        let seederPort = try #require(seeder.client.portStatus.listening)
        // The one in the middle gets nearly nothing itself, so it cannot be the source.
        let middle = try TestClient({ $0.torrentUploadLimit = 1 }, environment: { $0.tracker = FakeTracker.peers { [seederPort] } })
        let middleJob = try await middle.job(fixture)
        await middle.client.setLimits(global: 1, perJob: [:])
        _ = middle.client.start(middleJob, resume: false)
        await eventually { await middle.client.torrentSnapshot(middleJob.id)?.peersConnected == 1 }
        let middlePort = try #require(middle.client.portStatus.listening)

        let leecher = try TestClient(environment: { $0.tracker = FakeTracker.peers { [middlePort] } })
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { await leecher.client.torrentSnapshot(job.id)?.peersFromExchange == 1 }
        #expect(await leecher.client.session(job.id)?.origin(ofPort: seederPort) == .exchange)
        #expect(await leecher.client.session(job.id)?.hints(ofPort: seederPort) == [.isSeed, .isReachable, .prefersEncryption])
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        for client in [leecher, middle, seeder] { await client.client.shutDown() }
    }

    @Test func exchangeKeepsItsIntervals() async throws {
        let fixture = TorrentFixture.single("pex.bin", size: 100_000, trackers: [["http://127.0.0.1:9/a"]])
        let clock = ManualClock()
        let client = try TestClient(clock: clock, environment: noTracker)
        let (job, _) = try await client.seed(fixture)
        let session = try #require(client.client.session(job.id))
        let listener = try await ScriptedMetadataPeer.start(infoHash: fixture.infoHash, peerID: peerID(1), .silent)
        var others: [ScriptedMetadataPeer] = []
        func connect(_ peer: ScriptedMetadataPeer) async throws {
            await session.addPeers([try #require(PeerAddress(host: "127.0.0.1", port: peer.port))], .tracker)
            await advance { peer.handshakes.count == 1 }
        }
        func advance(_ step: Duration = .milliseconds(250), until condition: () async -> Bool) async {
            await eventually {
                await clock.advance(by: step)
                try? await Task.sleep(for: .milliseconds(5))
                return await condition()
            }
        }
        try await connect(listener)
        others.append(try await .start(infoHash: fixture.infoHash, peerID: peerID(2), .silent))
        try await connect(others[0])
        await advance { listener.exchanges.count == 1 }
        let sent = clock.now
        let first = try #require(PeerExchangeMessage(listener.exchanges[0]))
        #expect(first.added.map(\.address.port) == [others[0].port] && first.added[0].flags == .isReachable && first.dropped.isEmpty)

        // The next change is told a minute later, with who left.
        others.append(try await .start(infoHash: fixture.infoHash, peerID: peerID(3), .silent))
        try await connect(others[1])
        await others[0].broadcast(Data(repeating: 0xFF, count: 4))
        await advance { await client.client.torrentSnapshot(job.id)?.peersConnected == 2 }
        #expect(sent.duration(to: clock.now) < .seconds(50))
        await clock.advance(by: .seconds(55) - sent.duration(to: clock.now))
        #expect(listener.exchanges.count == 1)
        await advance { listener.exchanges.count == 2 }
        #expect(sent.duration(to: clock.now) >= .seconds(59))
        let second = try #require(PeerExchangeMessage(listener.exchanges[1]))
        #expect(second.added.map(\.address.port) == [others[1].port] && second.dropped.map(\.port) == [others[0].port])

        // Receiving: 200 addresses, and one message in 30 seconds.
        func message(_ ports: ClosedRange<UInt16>) -> Data {
            PeerExchangeMessage(added: ports.map { .init(address: PeerAddress(host: "127.0.0.1", port: $0)!) }).encoded
        }
        #expect(await session.feed("ut_pex", [message(1...250), message(300...310)]) == 2)
        #expect(await session.origin(ofPort: 200) == .exchange)
        #expect(await session.origin(ofPort: 201) == nil)
        #expect(await session.origin(ofPort: 305) == nil)
        #expect(await session.feed("ut_pex", Array(repeating: message(1...2), count: 200)) < 100)

        await client.changeSettings { $0.torrentPEXEnabled = false }
        await clock.advance(by: .seconds(31))
        #expect(await session.feed("ut_pex", [message(400...401)]) == 1)
        #expect(await session.origin(ofPort: 400) == nil)
        await client.client.shutDown()
    }

    @Test func exchangeMessages() throws {
        let (a, b, c) = (PeerAddress(host: "192.0.2.1", port: 1)!, PeerAddress(host: "2001:db8::1", port: 2)!, PeerAddress(host: "192.0.2.3", port: 3)!)
        let message = PeerExchangeMessage(added: [.init(address: a, flags: [.isSeed]), .init(address: c), .init(address: b, flags: [.supportsUTP])], dropped: [c, b])
        #expect(PeerExchangeMessage(message.encoded) == message)
        // An address without a port is skipped without moving the flags of the next.
        let shifted = Data("d5:added12:".utf8) + Data([1, 2, 3, 4, 0, 0, 5, 6, 7, 8, 0, 9]) + Data("7:added.f2:".utf8) + Data([1, 2]) + Data("e".utf8)
        #expect(PeerExchangeMessage(shifted)?.added == [.init(address: PeerAddress(host: "5.6.7.8", port: 9)!, flags: .isSeed)])
        #expect(PeerExchangeMessage(Data("de".utf8)) == PeerExchangeMessage())
        for bad in ["", "le", "d5:added5:abcdee", "d5:addedi1ee", "d7:dropped1:xe"] { #expect(PeerExchangeMessage(Data(bad.utf8)) == nil, "\(bad)") }
        // Strangers do not hear about the owner's network, and cannot name it.
        let (local, loopback) = (PeerAddress(host: "192.168.1.4", port: 1)!, PeerAddress(host: "127.0.0.1", port: 1)!)
        #expect(!local.maySpread(with: a) && !loopback.maySpread(with: a) && local.maySpread(with: loopback) && a.maySpread(with: a) && a.maySpread(with: local))
        for text in ["10.1.1.1", "172.16.0.1", "172.31.0.1", "169.254.1.1", "100.64.0.1", "fe80::1", "fd00::1", "::1"] { #expect(PeerAddress(host: text, port: 1)?.isLocal == true, "\(text)") }
        for text in ["172.32.0.1", "192.167.0.1", "8.8.8.8", "2001:db8::1", "100.128.0.1"] { #expect(PeerAddress(host: text, port: 1)?.isLocal == false, "\(text)") }

        var random = SeededGenerator(state: 14)
        let valid = message.encoded
        for _ in 0..<20_000 {
            var bytes = [UInt8](valid)
            for _ in 0...Int.random(in: 0..<4, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: .min ... .max, using: &random) }
            if Bool.random(using: &random) { bytes.removeLast(Int.random(in: 0..<bytes.count, using: &random)) }
            if let parsed = PeerExchangeMessage(Data(bytes)) { #expect(parsed.added.count <= 200 && parsed.dropped.count <= 200) }
        }
        let huge = PeerExchangeMessage(added: (1...5_000).map { .init(address: PeerAddress(host: "192.0.2.1", port: $0)!) }).encoded
        #expect(PeerExchangeMessage(huge)?.added.count == 200)
    }

    // MARK: Private torrents

    @Test(arguments: [true, false]) func T15_privateTorrentsLeaveNoTrace(isPrivate: Bool) async throws {
        let fixture = TorrentFixture.single("t15.bin", size: mebibyte, trackers: [["http://127.0.0.1:9/a"]], isPrivate: isPrivate)
        let node = try ScriptedNode()
        let clock = ManualClock()
        let client = try TestClient(clock: clock, { $0.torrentDHTEnabled = true }, environment: withDHT([node.port]))
        let (job, _) = try await client.seed(fixture)
        let peer = ScriptedPeer.connect(toPort: try #require(client.client.portStatus.listening))
        if !isPrivate { await eventually { client.client.dht?.nodePort != nil } }
        // Offers everything, including a node of its own.
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: peerID(1), reserved: [0, 0, 0, 0, 0, 0x10, 0, 1])
            + ScriptedMetadataPeer.extensionHandshake(metadataSize: nil, port: 9) + ScriptedPeer.frame(9, Data([UInt8(node.port >> 8), UInt8(node.port & 0xFF)])))
        let handshake = try await peer.receive(exactly: 68)
        #expect((handshake[27] & 1 != 0) == !isPrivate)
        let other = try await ScriptedMetadataPeer.start(infoHash: fixture.infoHash, peerID: peerID(2), .silent)
        await client.client.session(job.id)?.addPeers([try #require(PeerAddress(host: "127.0.0.1", port: other.port))], .tracker)
        await eventually {
            await clock.advance(by: .milliseconds(250))
            try? await Task.sleep(for: .milliseconds(5))
            return other.connectionCount == 1
        }
        for _ in 0..<100 {
            await clock.advance(by: .seconds(1))
            try await Task.sleep(for: .milliseconds(2))
        }
        if isPrivate {
            #expect(node.packets.isEmpty && client.client.dht?.nodePort == nil && other.exchanges.isEmpty)
        } else {
            #expect(!node.packets.isEmpty && !other.exchanges.isEmpty)
        }
        var ids: Set<UInt8> = []
        var extended: [String] = []
        await client.client.shutDown()
        while let message = try? await peer.receiveMessage() {
            ids.insert(message.id)
            if message.id == 20 { extended.append(String(decoding: message.payload, as: UTF8.self)) }
        }
        #expect(ids.contains(9) == !isPrivate)
        #expect(extended.contains { $0.contains("ut_pex") } == !isPrivate)
        #expect(extended.contains { $0.contains("5:added") } == !isPrivate)
    }

    @Test func aMagnetThatTurnsOutPrivateStopsUsingTheDHT() async throws {
        let metadata = Metadata(pieces: 4, isPrivate: true)
        let node = try ScriptedNode()
        let clock = ManualClock()
        let peer = try await ScriptedMetadataPeer.start(infoHash: metadata.hash, peerID: peerID(1), .serves(metadata.info))
        let client = try TestClient(clock: clock, { $0.torrentDHTEnabled = true }, environment: withDHT([node.port]))
        let job = try await magnetJob(client, metadata.hex)
        let log = EventLog(client.client.start(job, resume: false))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .gettingMetadata }
        let session = try #require(client.client.session(job.id))
        // As if the DHT had found it.
        await session.addPeers([try #require(PeerAddress(host: "127.0.0.1", port: peer.port))], .dht)
        await eventually {
            await clock.advance(by: .milliseconds(250))
            try? await Task.sleep(for: .milliseconds(5))
            return log.lastState?.metadataComplete == true
        }
        #expect(log.lastState?.isPrivate == true)
        #expect(await session.origin(ofPort: peer.port) == nil)
        await eventually { peer.closedCount == 1 }
        #expect(peer.exchanges.isEmpty)
        let count = node.packets.count
        await clock.advance(by: .seconds(120))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!node.packets[count...].contains { $0.data.range(of: metadata.hash) != nil })
        await client.client.shutDown()
    }

    // MARK: The service

    @Test func nodesAreKeptBetweenLaunches() async throws {
        let nodes = try await LoopbackNode.network(9)
        let fixture = TorrentFixture.single("again.bin", size: mebibyte)
        let seeder = try TestClient({ $0.torrentDHTEnabled = true }, environment: withDHT([nodes[0].port]))
        try await seeder.seed(fixture)
        await isAnnounced(fixture, to: nodes)
        let folder = try TemporaryDirectory()
        let first = try TestClient(folder: folder, { $0.torrentDHTEnabled = true }, environment: withDHT([nodes[0].port]))
        let other = TorrentFixture.single("other.bin", size: 1_000)
        try await first.seed(other)
        let service = try #require(first.client.dht)
        await eventually { await service.goodNodes >= 8 }
        let id = try #require(await service.nodeID)
        await first.client.shutDown()
        let file = folder.paths.dataDirectory.appending(path: "dht.dat")
        let saved = try #require(DHTFile(file, family: .ipv4))
        #expect(saved.id == id && saved.contacts.count >= 8)

        // No routers this time.
        let second = try TestClient(folder: folder, { $0.torrentDHTEnabled = true }, environment: withDHT([]))
        let log = EventLog(second.client.start(try await magnetJob(second, fixture.infoHashHex), resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(await second.client.dht?.nodeID == id)
        await second.client.shutDown()
        await seeder.client.shutDown()
        for node in nodes { await node.stop() }

        // A damaged file is as good as none, and one without good nodes does not replace the old one.
        #expect(DHTFile(file, family: .ipv4)?.contacts.isEmpty == false)
        try Data("d2:id3:abce".utf8).write(to: file)
        #expect(DHTFile(file, family: .ipv4) == nil)
        try DHTFile(id: id, contacts: saved.contacts).save(to: file, family: .ipv4)
        try DHTFile(id: .random(), contacts: []).save(to: file, family: .ipv6)
        #expect(DHTFile(file, family: .ipv4) == DHTFile(id: id, contacts: saved.contacts))
    }

    @Test func theServiceStopsTenMinutesAfterTheLastTorrent() async throws {
        let clock = ManualClock()
        let node = try await LoopbackNode(routers: [], clock: clock)
        node.service.stop(node.anchor)
        await clock.advance(by: .seconds(590))
        #expect(await node.service.isRunning)
        // Another one in between starts the wait again.
        node.service.start(node.anchor, port: { nil }, found: { _ in })
        await clock.advance(by: .seconds(60))
        #expect(await node.service.isRunning)
        node.service.stop(node.anchor)
        await clock.advance(by: .seconds(600))
        await eventually {
            await clock.advance(by: .seconds(1))
            let isRunning = await node.service.isRunning
            return await node.udp.port == nil && !isRunning
        }
        #expect(node.service.nodePort == nil)
        node.service.start(node.anchor, port: { nil }, found: { _ in })
        await eventually { node.service.nodePort != nil }
        await node.stop()
        #expect(await node.udp.port == nil)
    }

    @Test func settingsTurnTheDHTOnAndOffAndMoveIt() async throws {
        let client = try TestClient({ $0.torrentDHTEnabled = false }, environment: withDHT([]))
        try await client.seed(.single("set.bin", size: 1_000))
        let service = try #require(client.client.dht)
        #expect(service.nodePort == nil)
        await client.changeSettings { $0.torrentDHTEnabled = true }
        await eventually { service.nodePort != nil }
        let id = await service.nodeID

        let free = try ScriptedNode()
        // A port that is taken: the DHT goes on with another.
        await client.changeSettings { $0.torrentPort = Int(free.port) }
        await eventually { await client.client.udp.port == service.nodePort && service.nodePort != nil }
        #expect(service.nodePort != free.port)
        let unused = UInt16.random(in: 20_000..<40_000)
        await client.changeSettings { $0.torrentPort = Int(unused) }
        await eventually { service.nodePort == unused }
        #expect(await service.nodeID == id)
        await client.changeSettings { $0.torrentDHTEnabled = false }
        await eventually { await client.client.udp.port == nil }
        #expect(service.nodePort == nil)
        await client.client.shutDown()
    }

    /// Spec/13 section 8.1: the public routers are for the app alone.
    @Test func noTestCanReachAPublicRouter() async throws {
        #expect(DHTConfiguration.publicRouters.map(\.host) == ["router.bittorrent.com", "dht.transmissionbt.com", "router.utorrent.com"])
        #expect(DHTConfiguration.publicRouters.allSatisfy { $0.port == 6_881 })
        #expect(DHTConfiguration().routers(for: .live) == DHTConfiguration.publicRouters)
        #expect(DHTConfiguration().routers(for: .loopback { _ in true }).isEmpty)

        // Even when a test asks for them: refused before the name is looked up.
        let refused = Mutex<[String]>([])
        let resolved = Atomic(0)
        let client = try TestClient({ $0.torrentDHTEnabled = true }, environment: {
            $0.tracker = FakeTracker.peers { [] }
            $0.network = .loopback { host in
                if host == "127.0.0.1" { return true }
                refused.withLock { $0.append(host) }
                return false
            }
            $0.dht?.routers = DHTConfiguration.publicRouters
            $0.dht?.resolve = { _, _ in
                resolved.wrappingAdd(1, ordering: .relaxed)
                return []
            }
        })
        try await client.seed(.single("routers.bin", size: 1_000))
        await eventually { refused.withLock(\.count) >= 3 }
        #expect(Set(refused.withLock { $0 }) == Set(DHTConfiguration.publicRouters.map(\.host)))
        #expect(resolved.load(ordering: .relaxed) == 0)
        await client.client.shutDown()

        // And if a name had been resolved all the same, the socket would not send there.
        let outside = PeerAddress(host: "192.0.2.1", port: 6_881)!
        // A policy of its own: other tests check that the shared guard has seen nothing.
        final class Sink: DatagramHandler {
            func accepts(_ packet: Data) -> Bool { true }
            func receive(_ packet: Data, from address: PeerAddress) {}
        }
        let (udp, sink) = (UDPPort(policy: .loopback { $0 == "127.0.0.1" }), Sink())
        try await udp.register(sink, port: 0)
        #expect(await udp.send(Data("d".utf8), to: outside) == false)
        await udp.unregister(sink)
        #expect(await SystemResolver.addresses(of: DHTRouter(host: "127.0.0.1", port: 5), .ipv4) == [PeerAddress(host: "127.0.0.1", port: 5)])
    }

    @Test func garbageOnTheSocketIsSurvived() async throws {
        let node = try await LoopbackNode(routers: [])
        let stranger = try ScriptedNode()
        var random = SeededGenerator(state: 5)
        for _ in 0..<2_000 {
            let count = Int.random(in: 0..<2_000, using: &random)
            stranger.send(Data([UInt8(ascii: "d")] + (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) }), toPort: node.port)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(stranger.packets.isEmpty)
        stranger.send(Data("d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe".utf8), toPort: node.port)
        // The answer, and a ping to see who that was.
        await eventually { stranger.packets.count == 2 }
        #expect(stranger.packets.contains { $0.text.hasSuffix("e1:t2:aa1:y1:re") } && stranger.packets.contains { $0.text.contains("4:ping") })
        await node.stop()
    }

    @Test func oneVersionEverywhere() throws {
        #expect(PeerID.random().bytes.starts(with: Data("-MD1000-".utf8)))
        #expect(PeerID.random().clientName == "MacDM 1.0")
        #expect(ExtensionHandshake(ExtensionHandshake.encode(messages: [:], port: nil, extra: [:]))?.client == "MacDM 1.0")
    }
}
