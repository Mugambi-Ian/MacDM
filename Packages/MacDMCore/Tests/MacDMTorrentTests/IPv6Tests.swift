import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

private struct NoTCP: StreamConnecting {
    func stream(to address: PeerAddress) -> (any ByteStream)? { nil }
}

// IPv6 over `::1` (spec/13 sections 20.5 and 20.6). No IPv6 network is used or needed.
@Suite(.serialized) struct IPv6Tests {
    private static let here = "::1"

    private func usesOnlyIPv6(_ session: TorrentSession) async -> Bool {
        let known = await session.known
        return !known.isEmpty && known.keys.allSatisfy(\.isIPv6)
    }

    /// The tracker gives the seeder out in `peers6` (HTTP), or as 18-byte entries (UDP over IPv6).
    @Test(arguments: ["http", "udp"]) func T51_transferThroughATrackerOverIPv6(kind: String) async throws {
        let tracker = try await TorrentTracker.start(["--ipv6"])
        let fixture = TorrentFixture.single("six.bin", size: 3 * mebibyte + 9, trackers: [[kind == "http" ? tracker.httpURL : tracker.udpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        await eventually { !tracker.announces().isEmpty }
        let leecher = try TestClient()
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(await usesOnlyIPv6(session))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T51_transferOverUTP() async throws {
        let fixture = TorrentFixture.single("six utp.bin", size: 2 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient({ $0.torrentUTPEnabled = true }, environment: noTracker)
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient({ $0.torrentUTPEnabled = true }, environment: {
            $0.connector = NoTCP()
            $0.tracker = FakeTracker { _, _ in AnnounceResponse(interval: 1_800, peers: [PeerAddress(host: Self.here, port: port)!]) }
        })
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(await usesOnlyIPv6(session))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    /// As T14, with every connection over IPv6.
    @Test func T51_peerExchangeTellsOfIPv6Peers() async throws {
        let fixture = TorrentFixture.single("six pex.bin", size: 3 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient(environment: noTracker)
        try await seeder.seed(fixture)
        let seederPort = try #require(seeder.client.portStatus.listening)
        func only(_ port: UInt16) -> (inout TorrentEnvironment) -> Void {
            { $0.tracker = FakeTracker { _, _ in AnnounceResponse(interval: 1_800, peers: [PeerAddress(host: Self.here, port: port)!]) } }
        }
        let middle = try TestClient({ $0.torrentUploadLimit = 1 }, environment: only(seederPort))
        let middleJob = try await middle.job(fixture)
        await middle.client.setLimits(global: 1, perJob: [:])
        _ = middle.client.start(middleJob, resume: false)
        await eventually { await middle.client.torrentSnapshot(middleJob.id)?.peersConnected == 1 }
        let leecher = try TestClient(environment: only(try #require(middle.client.portStatus.listening)))
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { await leecher.client.torrentSnapshot(job.id)?.peersFromExchange == 1 }
        let session = try #require(leecher.client.session(job.id))
        #expect(await session.origin(ofPort: seederPort) == .exchange)
        #expect(await usesOnlyIPv6(session))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        for client in [leecher, middle, seeder] { await client.client.shutDown() }
    }

    @Test func T52_magnetThroughTheIPv6DHTAlone() async throws {
        let nodes = try await LoopbackNode.network(3, hosts: [Self.here])
        for node in nodes { await eventually { await node.service.goodIPv6Nodes == 2 } }
        for node in nodes { #expect(await node.service.goodNodes == 0) }
        let ports = nodes.map(\.port)
        let environment: (inout TorrentEnvironment) -> Void = {
            $0.tracker = FakeTracker.peers { [] }
            $0.dht?.routers = ports.map { DHTRouter(host: Self.here, port: $0) }
        }
        let fixture = TorrentFixture.single("dht six.bin", size: 2 * mebibyte)
        let seeder = try TestClient({ $0.torrentDHTEnabled = true }, environment: environment)
        try await seeder.seed(fixture)
        let hash = NodeID(Digest20(fixture.infoHash)!)
        await eventually { for node in nodes where await node.service.holdsOverIPv6(hash) { return true }; return false }
        let leecher = try TestClient({ $0.torrentDHTEnabled = true }, environment: environment)
        let job = try await magnetJob(leecher, fixture.infoHashHex)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(await usesOnlyIPv6(session))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
        for node in nodes { await node.stop() }
    }

    /// A node that knows the others over IPv4 only asks for `n6` as well, and so gets into the other DHT.
    @Test func T52_oneFamilyLeadsToTheOther() async throws {
        let both = try await LoopbackNode.network(3, hosts: ["127.0.0.1", Self.here])
        for node in both { await eventually { let (four, six) = await (node.service.goodNodes, node.service.goodIPv6Nodes); return four == 2 && six == 2 } }
        let newcomer = try await LoopbackNode(routers: [both[0].port])
        await eventually { await newcomer.service.goodIPv6Nodes > 0 }
        for node in both + [newcomer] { await node.stop() }
    }

    /// Our own id follows our address, but not more often than every 10 minutes.
    @Test func anIDThatDoesNotFitOurAddressIsReplaced() async throws {
        let clock = ManualClock()
        let node = try await LoopbackNode(routers: [], clock: clock)
        let service = node.service
        await eventually { await service.nodeID != nil }
        let addresses = try (1...3).map { try #require(PeerAddress(host: "198.18.0.\($0)", port: 0)) }
        let first = try #require(await service.nodeID)
        #expect(!first.isValid(for: addresses[0]))
        await service.weAreSeen(at: addresses[0])
        let second = try #require(await service.nodeID)
        #expect(second.isValid(for: addresses[0]))
        await service.weAreSeen(at: addresses[0])
        await service.weAreSeen(at: addresses[1])
        #expect(await service.nodeID == second)
        await clock.advance(by: .seconds(600))
        await service.weAreSeen(at: addresses[1])
        #expect(await service.nodeID?.isValid(for: addresses[1]) == true)
        await node.stop()
    }
}

extension DHTService {
    fileprivate func holdsOverIPv6(_ hash: NodeID) -> Bool {
        nodes[.ipv6]?.store.peers(for: hash, limit: 1, with: PeerAddress(host: "::1", port: 1)!, .zero).isEmpty == false
    }
}
