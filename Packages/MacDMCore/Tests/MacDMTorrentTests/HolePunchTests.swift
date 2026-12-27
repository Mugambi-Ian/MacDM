import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Hole punching (BEP 55, spec/13 section 20.4).

private let elsewhere = [["http://127.0.0.1:9/a"]]
private func bytes(_ hex: String) -> Data {
    let digits = Array(hex.filter { !$0.isWhitespace })
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
}
private func local(_ port: UInt16) -> PeerAddress { PeerAddress(host: "127.0.0.1", port: port)! }

@Test func T50_messageLayout() throws {
    // Typed in from the table in BEP 55.
    let rendezvous = bytes("00 00 01020304 1ae1 00000000")
    #expect(HolePunchMessage(rendezvous) == HolePunchMessage(.rendezvous, PeerAddress(host: "1.2.3.4", port: 6_881)!))
    let connect = bytes("01 01 20010db8000000000000000000000001 0050 00000000")
    #expect(HolePunchMessage(connect) == HolePunchMessage(.connect, PeerAddress(host: "2001:db8::1", port: 80)!))
    let error = bytes("02 00 01020304 1ae1 00000003")
    #expect(HolePunchMessage(error) == HolePunchMessage(.error(.noSupport), PeerAddress(host: "1.2.3.4", port: 6_881)!))
    for message in [rendezvous, connect, error] { #expect(HolePunchMessage(message)?.encoded == message) }
    #expect(HolePunchMessage(bytes("01 00 01020304 1ae1"))?.kind == .connect)
    #expect(HolePunchMessage(bytes("02 00 01020304 1ae1 00000009"))?.kind == .error(nil))
    for bad in ["", "00", "00 00 010203", "00 01 01020304 1ae1 00000000", "00 02 01020304 1ae1 00000000", "03 00 01020304 1ae1 00000000", "02 00 01020304 1ae1"] {
        #expect(HolePunchMessage(bytes(bad)) == nil, "\(bad)")
    }
    var random = SeededGenerator(state: 50)
    for _ in 0..<20_000 { _ = HolePunchMessage(Data((0..<Int.random(in: 0...40, using: &random)).map { _ in .random(in: 0...3, using: &random) })) }
}

@Test func T50_limits() async {
    let limiter = HolePunchLimiter()
    let (relay, target) = (local(1), local(2))
    #expect(limiter.allows([.order(relay), .orders, .target(target)], now: .zero))
    // The same address again only half a minute later; being refused costs nothing.
    #expect(!limiter.allows([.order(relay), .orders, .target(target)], now: .seconds(29)))
    #expect(limiter.allows([.order(relay), .orders, .target(target)], now: .seconds(30)))
    // Many relays with many addresses share one limit.
    let count = (0..<500).count { limiter.allows([.order(local(UInt16(1_000 + $0))), .orders, .target(local(UInt16(2_000 + $0)))], now: .seconds(100)) }
    #expect(count == 20)
    // Hosts it has not heard of for a while do not take up room.
    var allowed = 0
    for index in 0..<2_500 as Range<UInt16> {
        // Leaves the thread to other tests now and then.
        if index % 100 == 0 { await Task.yield() }
        if limiter.allows([.request(local(3_000 + index))], now: .seconds(200)) { allowed += 1 }
    }
    #expect(allowed <= HolePunchLimiter.maximumEntries)
    #expect(limiter.allows([.request(local(60_000))], now: .seconds(300)))
}

/// Plays a peer that has said hello and the extension handshake.
private final class Caller: Sendable {
    let peer: ScriptedPeer
    let port: UInt16
    /// The id the client wants hole punch messages under. nil: not offered.
    let id: UInt8?

    /// `port`: where it says it listens. `supports`: it knows hole punching, under the id 9.
    init(_ client: TestClient, _ torrent: Data, port: UInt16, supports: Bool = true) async throws {
        self.port = port
        peer = ScriptedPeer.connect(toPort: try #require(client.client.portStatus.listening))
        try await peer.send(ScriptedPeer.handshake(infoHash: torrent, peerID: "-XX0001-" + String(format: "%012d", Int(port))))
        _ = try await peer.receive(exactly: 68)
        let offered = supports ? "12:ut_holepunchi9e" : ""
        try await peer.send(ScriptedPeer.frame(20, Data([0]) + Data("d1:md\(offered)e1:pi\(port)ee".utf8)))
        var found: UInt8?
        while true {
            guard let message = try await peer.receiveMessage(), message.id == 20, message.payload.first == 0 else { continue }
            found = ExtensionHandshake(Data(message.payload.dropFirst()))?.messages["ut_holepunch"]
            break
        }
        id = found
    }

    func send(_ message: HolePunchMessage, as other: UInt8? = nil) async throws {
        try await peer.send(ScriptedPeer.frame(20, Data([try #require(other ?? id)]) + message.encoded))
    }

    /// The next hole punch message.
    func next() async throws -> HolePunchMessage {
        while true {
            guard let message = try await peer.receiveMessage(), message.id == 20, message.payload.first == 9 else { continue }
            return try #require(HolePunchMessage(Data(message.payload.dropFirst())))
        }
    }
}

@Suite(.serialized) struct HolePunchTests {
    private func client(clock: any Clock<Duration> = ContinuousClock(), _ peers: @escaping @Sendable () -> [UInt16] = { [] },
                        _ change: (inout Settings) -> Void = { _ in }) throws -> TestClient {
        try TestClient(clock: clock) {
            $0.torrentUTPEnabled = true
            change(&$0)
        } environment: { $0.tracker = FakeTracker.peers(peers) }
    }

    @Test func T50_relayAnswers() async throws {
        let fixture = TorrentFixture.single("t50r.bin", size: 100_000, trackers: elsewhere)
        let relay = try client()
        let session = try #require(relay.client.session(try await relay.seed(fixture).job.id))
        let a = try await Caller(relay, fixture.infoHash, port: 20_001)
        let b = try await Caller(relay, fixture.infoHash, port: 20_002)
        let deaf = try await Caller(relay, fixture.infoHash, port: 20_003, supports: false)
        await eventually { await session.assumedPorts.count == 3 }

        try await a.send(.init(.rendezvous, local(20_002)))
        #expect(try await b.next() == .init(.connect, local(20_001)))
        #expect(try await a.next() == .init(.connect, local(20_002)))
        for (port, failure) in [(20_003, .noSupport), (20_009, .notConnected), (0, .noSuchPeer), (20_001, .noSuchPeer)] as [(UInt16, HolePunchMessage.Failure)] {
            let address = PeerAddress(ip: [127, 0, 0, 1], port: port)!
            try await a.send(.init(.rendezvous, address))
            #expect(try await a.next() == .init(.error(failure), address))
        }
        await session.markSelf(local(20_010))
        try await a.send(.init(.rendezvous, local(20_010)))
        #expect(try await a.next() == .init(.error(.noSelf), local(20_010)))
        // One that has not said that it knows the extension is not served.
        try await deaf.send(.init(.rendezvous, local(20_002)))
        // Nor is one that asks too often: 10 at once, 6 of them used. The rest stays without an answer.
        for _ in 0..<40 { try await a.send(.init(.rendezvous, local(20_009))) }
        for _ in 0..<4 { #expect(try await a.next().kind == .error(.notConnected)) }
        try await b.send(.init(.rendezvous, local(20_009)))
        #expect(try await b.next().kind == .error(.notConnected))
        await relay.client.shutDown()
    }

    @Test func T50_neverAcrossTorrentsNorForPrivateOnes() async throws {
        let first = TorrentFixture.single("t50a.bin", size: 100_000, seed: 1, trackers: elsewhere)
        let second = TorrentFixture.single("t50b.bin", size: 100_000, seed: 2, trackers: elsewhere)
        let secret = TorrentFixture.single("t50p.bin", size: 100_000, seed: 3, trackers: elsewhere, isPrivate: true)
        let relay = try client()
        for fixture in [first, second] { try await relay.seed(fixture) }
        let secretSession = try #require(relay.client.session(try await relay.seed(secret).job.id))
        let a = try await Caller(relay, first.infoHash, port: 20_001)
        let elsewhere = try await Caller(relay, second.infoHash, port: 20_002)
        #expect(elsewhere.id != nil)
        let hidden = try await Caller(relay, secret.infoHash, port: 20_003)
        #expect(a.id != nil && hidden.id == nil)
        for port in [20_002, 20_003] as [UInt16] {
            try await a.send(.init(.rendezvous, local(port)))
            #expect(try await a.next() == .init(.error(.notConnected), local(port)))
        }
        // The private torrent does not call anybody on the word of a peer either, whatever id that tries.
        let trap = RawSocket()
        // 1 is the exchange of metadata.
        for id in 2...6 as ClosedRange<UInt8> { try await hidden.send(.init(.connect, local(trap.port)), as: id) }
        try await a.send(.init(.connect, local(trap.port)))
        await eventually { !trap.packets.isEmpty }
        #expect(await !secretSession.knows(local(trap.port)))
        await relay.client.shutDown()
    }

    @Test func T50_ordersToCallAreLimited() async throws {
        let fixture = TorrentFixture.single("t50l.bin", size: 100_000, trackers: elsewhere)
        let target = try client()
        let session = try #require(target.client.session(try await target.seed(fixture).job.id))
        let relay = try await Caller(target, fixture.infoHash, port: 20_001)
        let traps = (0..<12).map { _ in RawSocket() }
        for _ in 0..<5 { for trap in traps { try await relay.send(.init(.connect, local(trap.port))) } }
        // Marks the end: everything before it has been handled.
        try await relay.send(.init(.rendezvous, local(20_009)))
        _ = try await relay.next()
        await eventually { traps.count { !$0.packets.isEmpty } == 5 }
        #expect(await session.halfOpen == 5)
        // Nothing but connection requests over uTP goes there.
        for packet in traps.flatMap(\.packets) { #expect(UTPPacket(packet)?.kind == .syn && packet.count == UTPPacket.headerLength) }
        await target.client.shutDown()
    }

    @Test func T50_punchThroughARelay() async throws {
        let fixture = TorrentFixture.single("t50.bin", size: 8 * mebibyte, trackers: elsewhere)
        let shim = DatagramShim(seed: 50)
        // In the middle: reachable, and too slow to be the source.
        let relay = try client()
        let relayJob = try await relay.job(fixture)
        await relay.client.setLimits(global: 100_000, perJob: [:])
        let relayLog = EventLog(relay.client.start(relayJob, resume: false))
        await eventually { relay.client.portStatus.listening != nil }
        let relayPort = try shim.join(try #require(relay.client.portStatus.listening))
        let middle = try #require(relay.client.session(relayJob.id))

        // Behind a firewall: the seeder. It hears of nobody through peer exchange, so it will not
        // open its firewall to the leecher by itself.
        let (seeder, seederPort) = try walledClient(shim, relayPort) { $0.torrentPEXEnabled = false }
        try await seeder.seed(fixture)
        await eventually { if let port = seederPort.value { await middle.assumedPorts.contains(port) } else { false } }
        let target = try #require(seederPort.value)

        // Behind another one: the leecher.
        let (leecher, _) = try walledClient(shim, relayPort)
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually(within: .seconds(120)) {
            await leecher.client.torrentSnapshot(job.id)?.peers.contains { $0.address == "127.0.0.1:\(target)" && $0.transport == .utp } == true
        }
        // The first contact was stopped, and then it was not.
        #expect(shim.counts.blocked > 0)
        let finished = try #require(await log.finish(within: .seconds(120)))
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(relayLog.finished == nil)
        for client in [leecher, seeder, relay] { await client.client.shutDown() }
    }

    private final class PortBox: Sendable {
        private let state = Mutex<(client: TestClient?, port: UInt16?)>((nil, nil))
        var value: UInt16? { state.withLock { $0.port } }
        func hold(_ client: TestClient) { state.withLock { $0.client = client } }

        /// Once the client has a port, and before it calls anybody.
        func join(_ shim: DatagramShim) throws {
            guard value == nil, let client = state.withLock({ $0.client.take() }) else { return }
            let port = try shim.join(try #require(client.client.portStatus.listening), isFirewalled: true)
            // As a router would have it: this is the port others are told.
            client.client.routerMapped(port)
            state.withLock { $0.port = port }
        }
    }

    /// A client that only those can reach whom it has written to. It knows the relay.
    private func walledClient(_ shim: DatagramShim, _ relay: UInt16, _ change: (inout Settings) -> Void = { _ in }) throws -> (TestClient, PortBox) {
        let box = PortBox()
        let client = try TestClient {
            $0.torrentUTPEnabled = true
            change(&$0)
        } environment: {
            $0.tracker = FakeTracker { _, _ in
                try box.join(shim)
                return AnnounceResponse(interval: 1_800, peers: [local(relay)])
            }
        }
        box.hold(client)
        return (client, box)
    }
}

extension TorrentSession {
    fileprivate var assumedPorts: [UInt16] { peers.values.filter { $0.isReady && $0.handshake != nil }.compactMap { $0.listenAddress?.port } }
    fileprivate var halfOpen: Int { peers.values.count { !$0.isReady } }
    fileprivate func markSelf(_ address: PeerAddress) { selfAddresses.insert(address) }
    fileprivate func knows(_ address: PeerAddress) -> Bool { known[address] != nil }
}
