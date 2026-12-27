import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Local peer discovery (BEP 14), and which peers are tried first. No packet leaves the process: the
// multicast groups are played by this object, and a client that may reach only this Mac has no others.
private final class FakeMulticast: Sendable {
    private struct State {
        var listeners: [ObjectIdentifier: @Sendable (Data, PeerAddress) -> Void] = [:]
        var sent: [(packet: Data, family: DHTFamily)] = []
        var opened = 0
    }
    private let state = Mutex(State())

    var sent: [(packet: Data, family: DHTFamily)] { state.withLock { $0.sent } }
    var listeners: Int { state.withLock { $0.listeners.count } }
    var opened: Int { state.withLock { $0.opened } }

    /// Everybody hears it, also the sender, as with real multicast on one Mac.
    func deliver(_ packet: Data, from address: PeerAddress) { for listener in state.withLock({ Array($0.listeners.values) }) { listener(packet, address) } }

    func channel() -> any MulticastChannel { Channel(group: self) }

    private final class Channel: MulticastChannel {
        let group: FakeMulticast
        init(group: FakeMulticast) { self.group = group }
        func open(_ receive: @escaping @Sendable (Data, PeerAddress) -> Void) {
            group.state.withLock {
                $0.listeners[ObjectIdentifier(self)] = receive
                $0.opened += 1
            }
        }
        func send(_ packet: Data, _ family: DHTFamily) {
            group.state.withLock { $0.sent.append((packet, family)) }
            group.deliver(packet, from: PeerAddress(host: family == .ipv4 ? "127.0.0.1" : "::1", port: 6_771)!)
        }
        func close() { _ = group.state.withLock { $0.listeners.removeValue(forKey: ObjectIdentifier(self)) } }
    }
}

private let hash = Digest20(hex: "0123456789abcdef0123456789abcdef01234567")!
private let other = Digest20(hex: "ffffffffffffffffffffffffffffffffffffffff")!
/// Not `LoopbackGuard`, whose record of refusals is for mistakes: here one is refused on purpose.
private let loopback = NetworkPolicy.loopback(allowsHost: { ["127.0.0.1", "::1"].contains($0) })

struct LocalDiscoveryTests {
    /// Typed from the text of the standard.
    @Test func messagesByteForByte() {
        let message = LocalAnnouncement(port: 6_881, infoHashes: [hash], cookie: "abc")
        #expect(message.encoded(for: .ipv4) == Data("""
            BT-SEARCH * HTTP/1.1\r
            Host: 239.192.152.143:6771\r
            Port: 6881\r
            Infohash: 0123456789abcdef0123456789abcdef01234567\r
            cookie: abc\r
            \r
            \r\n
            """.utf8))
        #expect(message.encoded(for: .ipv6) == Data("BT-SEARCH * HTTP/1.1\r\nHost: [ff15::efc0:988f]:6771\r\nPort: 6881\r\nInfohash: 0123456789abcdef0123456789abcdef01234567\r\ncookie: abc\r\n\r\n\r\n".utf8))
        #expect(LocalAnnouncement.group(.ipv4).description == "239.192.152.143:6771")
        #expect(LocalAnnouncement.group(.ipv6).description == "[ff15::efc0:988f]:6771")
        #expect(LocalAnnouncement(message.encoded(for: .ipv6)) == message)
        // As another client writes it: no cookie, other letters, two torrents.
        #expect(LocalAnnouncement(Data("BT-SEARCH * HTTP/1.1\r\nHOST: 239.192.152.143:6771\r\nPORT:51413\r\nINFOHASH: 0123456789ABCDEF0123456789ABCDEF01234567\r\nInfohash: \(other.hex)\r\n\r\n\r\n".utf8))
            == LocalAnnouncement(port: 51_413, infoHashes: [hash, other]))
        let full = LocalAnnouncement(port: 65_535, infoHashes: Array(repeating: hash, count: LocalAnnouncement.maximumHashes), cookie: String(repeating: "f", count: 16))
        #expect(full.encoded(for: .ipv6).count <= LocalAnnouncement.maximumPacket)
        let bad = ["", "BT-SEARCH * HTTP/1.1", "M-SEARCH * HTTP/1.1\r\nPort: 1\r\nInfohash: \(hash.hex)\r\n\r\n", "BT-SEARCH * HTTP/1.1\r\nPort: 0\r\nInfohash: \(hash.hex)\r\n\r\n",
                   "BT-SEARCH * HTTP/1.1\r\nPort: 70000\r\nInfohash: \(hash.hex)\r\n\r\n", "BT-SEARCH * HTTP/1.1\r\nInfohash: \(hash.hex)\r\n\r\n",
                   "BT-SEARCH * HTTP/1.1\r\nPort: 5\r\nInfohash: 0123\r\n\r\n", "BT-SEARCH * HTTP/1.1\r\nPort: 5\r\nInfohash: \(hash.hex)\r\nX: \(String(repeating: "x", count: 1_400))\r\n\r\n"]
        for text in bad { #expect(LocalAnnouncement(Data(text.utf8)) == nil, "\(text.prefix(80))") }
        #expect(LocalAnnouncement(Data([0xFF, 0xFE, 0])) == nil)
    }

    /// The promise that no test and no debug launch sends multicast.
    @Test func noMulticastWhereOnlyThisMacMayBeReached() throws {
        #expect(LiveMulticast(policy: loopback) == nil)
        let client = try TestClient { $0.torrentLSDEnabled = true }
        #expect(client.client.localDiscovery == nil)
    }

    @Test func T49_twoClientsFindEachOther() async throws {
        let group = FakeMulticast()
        let fixture = TorrentFixture.single("lsd.bin", size: 2 * mebibyte)
        let environment: (inout TorrentEnvironment) -> Void = { $0.tracker = FakeTracker.peers { [] }; $0.multicast = { group.channel() } }
        let seeder = try TestClient(environment: environment)
        try await seeder.seed(fixture)
        let leecher = try TestClient({ $0.torrentUploadLimit = 1_000_000 }, environment: environment)
        await leecher.client.setLimits(global: 600_000, perJob: [:])
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { await leecher.client.torrentSnapshot(job.id)?.peersConnected == 1 }
        let snapshot = try #require(await leecher.client.torrentSnapshot(job.id))
        #expect(snapshot.peersFromLocalDiscovery == 1 || snapshot.peers.first?.source == .incoming)
        await leecher.client.setLimits(global: nil, perJob: [:])
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        let port = try #require(seeder.client.portStatus.listening)
        #expect(group.sent.contains { String(decoding: $0.packet, as: UTF8.self).contains("Port: \(port)\r\nInfohash: \(fixture.infoHashHex)\r\n") })
        await leecher.client.shutDown()
        await seeder.client.shutDown()
        await eventually { group.listeners == 0 }
    }

    @Test func T49_privateTorrentsAreNeverAnnounced() async throws {
        let group = FakeMulticast()
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [] }; $0.multicast = { group.channel() } })
        let fixture = TorrentFixture.single("secret.bin", size: 100_000, trackers: [["http://127.0.0.1:9/a"]], isPrivate: true)
        let (job, _) = try await client.seed(fixture)
        // A public one shows that announcements would have gone out by now.
        try await client.seed(.single("open.bin", size: 100_000))
        await eventually { group.sent.count >= 2 }
        #expect(!group.sent.contains { String(decoding: $0.packet, as: UTF8.self).contains(fixture.infoHashHex) })
        // Nor does it listen to one.
        group.deliver(LocalAnnouncement(port: 7_777, infoHashes: [Digest20(fixture.infoHash)!]).encoded(for: .ipv4), from: PeerAddress(host: "127.0.0.1", port: 6_771)!)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await client.client.session(job.id)?.origin(ofPort: 7_777) == nil)
        await client.client.shutDown()
    }

    @Test func intervalsCookiesAndTheSetting() async throws {
        let (group, clock) = (FakeMulticast(), ManualClock())
        let discovery = LocalDiscovery(channel: group.channel(), policy: loopback, time: .make(clock), isEnabled: false)
        let found = Mutex<[PeerAddress]>([])
        let torrent = InfoHash(v1: hash)
        discovery.start(torrent, port: { 5_000 }) { peers in found.withLock { $0 += peers } }
        await discovery.apply(isEnabled: false)
        #expect(group.opened == 0)
        /// Announcements so far; each goes to both groups.
        func announcements() -> Int { group.sent.count { $0.family == .ipv4 } }
        /// Moves the clock second by second until there are so many. Returns how long that took.
        func advance(until count: Int) async -> Duration {
            let start = clock.now
            await eventually {
                await clock.advance(by: .seconds(1))
                try? await Task.sleep(for: .milliseconds(10))
                return announcements() >= count
            }
            #expect(announcements() == count)
            return start.duration(to: clock.now)
        }
        await discovery.apply(isEnabled: true)
        _ = await advance(until: 1)
        #expect(group.sent.count == 2)
        // Its own message came back and was not taken for a peer.
        #expect(found.withLock { $0.isEmpty })
        #expect(await advance(until: 2) >= .seconds(299))

        // Asking for more, stopping and starting, or a new network: once a minute at most.
        discovery.refresh(torrent)
        discovery.stop(torrent)
        discovery.start(torrent, port: { 5_001 }) { peers in found.withLock { $0 += peers } }
        await discovery.networkDidChange()
        let pause = await advance(until: 3)
        #expect(pause >= .seconds(59) && pause < .seconds(290))
        #expect(String(decoding: group.sent.last!.packet, as: UTF8.self).contains("Port: 5001\r\n"))

        let sender = PeerAddress(host: "127.0.0.1", port: 6_771)!
        group.deliver(LocalAnnouncement(port: 6_000, infoHashes: [other, hash], cookie: "x").encoded(for: .ipv4), from: sender)
        group.deliver(LocalAnnouncement(port: 6_001, infoHashes: [other]).encoded(for: .ipv4), from: sender)
        // Refused by the policy, as every address is asked for.
        group.deliver(LocalAnnouncement(port: 6_002, infoHashes: [hash]).encoded(for: .ipv4), from: PeerAddress(host: "192.0.2.1", port: 6_771)!)
        await discovery.apply(isEnabled: true)
        #expect(found.withLock { $0.map(\.port) } == [6_000])
        // A flood is cut off.
        for index in 0..<1_000 { group.deliver(LocalAnnouncement(port: UInt16(7_000 + index), infoHashes: [hash]).encoded(for: .ipv4), from: sender) }
        await discovery.apply(isEnabled: true)
        #expect(found.withLock { $0.count } <= 1 + 2 * LocalDiscovery.maximumPerSecond)

        await discovery.apply(isEnabled: false)
        #expect(group.listeners == 0)
        await discovery.shutDown()
    }

    @Test func neighboursAreThoseOnOurNetworks() {
        let v4 = LocalSubnet(interface: 1, address: Data([192, 168, 7, 20]), mask: Data([255, 255, 254, 0]))
        #expect(v4.contains(PeerAddress(host: "192.168.6.1", port: 1)!) && !v4.contains(PeerAddress(host: "192.168.8.1", port: 1)!))
        #expect(!v4.contains(PeerAddress(host: "::1", port: 1)!))
        let v6 = LocalSubnet(interface: 1, address: PeerAddress(host: "2001:db8:1:2::5", port: 1)!.ip, mask: Data(repeating: 0xFF, count: 8) + Data(count: 8))
        #expect(v6.contains(PeerAddress(host: "2001:db8:1:2:ffff::1", port: 1)!) && !v6.contains(PeerAddress(host: "2001:db8:1:3::1", port: 1)!))
        // Reads the interfaces; sends nothing.
        #expect(LocalSubnet.current().allSatisfy { $0.address.count == $0.mask.count && $0.interface != 0 && $0.address.first != 127 })
    }

    // MARK: Order of attempts, and upload-only peers

    @Test func neighboursThenAcquaintancesThenPriority() async throws {
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [] } })
        let (job, _) = try await client.seed(.single("order.bin", size: 100_000))
        let session = try #require(client.client.session(job.id))
        client.client.external[.ipv4] = PeerAddress(host: "123.213.32.10", port: 0)
        let strangers = (1...20).map { PeerAddress(host: "98.76.\($0).32", port: 6_881)! }
        let (neighbour, friend) = (PeerAddress(host: "192.168.1.9", port: 1)!, PeerAddress(host: "98.77.1.1", port: 1)!)
        let order = await session.order(neighbour, friend, strangers)
        #expect(order.prefix(2) == [neighbour, friend])
        // The priorities have their own vectors in StandardsTests.
        let own = PeerAddress(host: "123.213.32.10", port: client.client.portStatus.announced)!
        #expect(order.dropFirst(2).map { PeerPriority.of(own, $0)! } == strangers.map { PeerPriority.of(own, $0)! }.sorted(by: >))
        await client.client.shutDown()
    }

    /// BEP 21, against a peer played by hand.
    @Test func uploadOnlyIsSaidAndUnderstood() async throws {
        let fixture = TorrentFixture.single("only.bin", size: 100_000, trackers: [["http://127.0.0.1:9/a"]])
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [] } })
        let job = try await client.job(fixture, seedPolicy: .forever)
        let log = EventLog(client.client.start(job, resume: false))
        // The port is open before the torrent takes part; until then callers are turned away.
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading && client.client.portStatus.listening != nil }
        let peer = ScriptedPeer.connect(toPort: try #require(client.client.portStatus.listening))
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-uploadonly01") + ScriptedPeer.frame(20, Data([0]) + Data("d1:mdee".utf8)))
        _ = try await peer.receive(exactly: 68)
        func handshake() async throws -> String {
            while true { if let message = try await peer.receiveMessage(), message.id == 20, message.payload.first == 0 { return String(decoding: message.payload, as: UTF8.self) } }
        }
        #expect(try await !handshake().contains("upload_only"))

        let seeder = try await ScriptedSeeder.start(fixture) { fixture.data(offset: $0, length: $1) }
        let session = try #require(client.client.session(job.id))
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: seeder.port)!], .tracker)
        #expect(try await handshake().contains("11:upload_onlyi1e"))
        try #require(await log.finish() != nil)
        // It has nothing, and says that it wants nothing: of no use to a complete client.
        try await peer.send(ScriptedPeer.frame(20, Data([0]) + Data("d1:mde11:upload_onlyi1ee".utf8)))
        #expect(await peer.waitForClose(within: .seconds(30)))
        await client.client.shutDown()
    }
}

private extension TorrentSession {
    func order(_ neighbour: PeerAddress, _ friend: PeerAddress, _ strangers: [PeerAddress]) -> [PeerAddress] {
        var ready = Dictionary(uniqueKeysWithValues: strangers.map { ($0, KnownPeer(origin: .tracker)) })
        ready[neighbour] = KnownPeer(origin: .local)
        ready[friend] = KnownPeer(origin: .tracker, hasConnected: true)
        return order(ready)
    }
}
