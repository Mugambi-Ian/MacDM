import Foundation
import MacDMEngine
import MacDMModels
import MacDMQueue
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Torrents through a proxy (spec/13 section 20.16). T67.

/// A UDP port that only counts.
private final class DatagramSink: DatagramHandler {
    let count = Atomic(0)
    let udp = UDPPort(policy: .loopback { _ in true })
    let port: UInt16

    init() async throws {
        final class Relay: DatagramHandler {
            let target = Mutex<DatagramSink?>(nil)
            func accepts(_ packet: Data) -> Bool { true }
            func receive(_ packet: Data, from address: PeerAddress) { target.withLock { $0 }?.receive(packet, from: address) }
        }
        let relay = Relay()
        port = try await udp.register(relay, port: 0)
        relay.target.withLock { $0 = self }
    }

    func accepts(_ packet: Data) -> Bool { true }
    func receive(_ packet: Data, from address: PeerAddress) { count.wrappingAdd(1, ordering: .relaxed) }
}

/// Local discovery that writes down whether anything was sent.
private final class QuietMulticast: MulticastChannel {
    let sent = Atomic(0)
    let opened = Atomic(0)
    func open(_ receive: @escaping @Sendable (Data, PeerAddress) -> Void) { opened.wrappingAdd(1, ordering: .relaxed) }
    func close() {}
    func send(_ packet: Data, _ family: DHTFamily) { sent.wrappingAdd(1, ordering: .relaxed) }
}

private let login = (user: "owner", password: "s3cret:pass")

private func everythingOn(_ settings: inout Settings, _ proxy: String, isUsed: Bool = true) {
    settings.proxy = proxy
    // Not for torrents.
    settings.proxyBypass = ["127.0.0.1", "tracker.invalid", "*"]
    settings.torrentUseProxy = isUsed
    settings.torrentUTPEnabled = true
    settings.torrentDHTEnabled = true
    settings.torrentLSDEnabled = true
    settings.torrentListenEnabled = true
    settings.torrentPortForwarding = true
}

@Suite(.serialized) struct ProxyTests {
    /// The tracker has a name that only the proxy knows, so that an announce that arrives went through it.
    @Test func T67_trackersAndPeersGoThroughSOCKSAndNothingElseIsSent() async throws {
        let tracker = try await TorrentTracker.start()
        let port = try #require(URLComponents(string: tracker.httpURL)?.port)
        let proxy = try await TestProxy(.socks5, login: login, names: ["tracker.invalid": nil])
        let (udpTracker, router, mapper) = (try await DatagramSink(), try await DatagramSink(), try await DatagramSink())
        let trackers = [["http://tracker.invalid:\(port)/announce"], ["udp://127.0.0.1:\(udpTracker.port)"]]
        let fixture = TorrentFixture.single("t67.bin", size: 3 * mebibyte, trackers: trackers)
        // Reachable over UDP as well, if only somebody tried.
        let seeder = try TestClient { $0.torrentUTPEnabled = true } environment: { $0.tracker = FakeTracker.peers { [] } }
        let seeding = try await seeder.seed(fixture)
        let seederPort = try #require(seeder.client.portStatus.listening)

        let uses = Mutex<[NetworkUse: Int]>([:])
        let hosts = Mutex<Set<String>>([])
        let multicast = QuietMulticast()
        let leecher = try TestClient { everythingOn(&$0, "socks5://\(login.user)@127.0.0.1:\(proxy.port)") } environment: {
            $0.network = .loopback { host in
                hosts.withLock { _ = $0.insert(host) }
                return ["127.0.0.1", "::1", "tracker.invalid"].contains(host)
            }
            $0.network.observe = { use in uses.withLock { $0[use, default: 0] += 1 } }
            $0.configureSession = { _ in }
            $0.proxyPassword = { login.password }
            $0.dht = DHTConfiguration(routers: [DHTRouter(host: "127.0.0.1", port: router.port)])
            $0.multicast = { multicast }
            $0.forwarding = .loopback(mappingPort: mapper.port, searchPort: mapper.port)
            $0.ipv6 = { PeerAddress(host: "2001:db8::7", port: 1) }
        }
        let job = try await leecher.job(fixture, seedPolicy: .forever)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { tracker.announces().contains { $0.event == "started" } }
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: seederPort)!], .tracker)

        // Whoever talks to the seeder is the proxy.
        let other = try #require(seeder.client.session(seeding.job.id))
        await eventually { await !other.readyPorts.isEmpty }
        let remotes = await other.peerPorts
        #expect(Set(remotes).isSubset(of: proxy.outgoingPorts), "\(remotes)")
        await eventually { log.lastState?.metadataComplete == true && log.finished != nil }
        let finished = try #require(log.finished)
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await eventually { tracker.announces().contains { $0.event == "completed" } }
        await leecher.client.networkDidChange()
        await eventually { await leecher.client.torrentSnapshot(job.id)?.trackers.contains { if case .failed = $0.status { true } else { false } } == true }

        #expect(leecher.client.portStatus.listening == nil && leecher.client.portForwardingStatus.state == .off)
        #expect(await leecher.client.torrentSnapshot(job.id)?.peers.allSatisfy { $0.transport == .tcp } == true)
        await leecher.client.shutDown()
        await seeder.client.shutDown()

        let made = uses.withLock { $0 }
        #expect(Set(made.keys) == [.trackerSession, .connection(host: "127.0.0.1", port: proxy.port)], "\(made)")
        for sink in [udpTracker, router, mapper] { #expect(sink.count.load(ordering: .relaxed) == 0) }
        #expect(multicast.sent.load(ordering: .relaxed) == 0 && multicast.opened.load(ordering: .relaxed) == 0)
        #expect(proxy.refusals == 0)
        // The name was not looked up here, and the address behind the proxy stays unknown.
        #expect(proxy.requests.contains(.init(host: "tracker.invalid", port: UInt16(port), isName: true)))
        #expect(proxy.requests.contains(.init(host: "127.0.0.1", port: seederPort, isName: false)))
        #expect(tracker.announces().allSatisfy { $0.query?.contains("ipv6") != true })
    }

    @Test func T67_withoutAUsableProxyNothingIsContacted() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("t67b.bin", size: mebibyte, trackers: [[tracker.httpURL.replacing("127.0.0.1", with: "tracker.invalid")], [tracker.httpURL], [tracker.udpURL]])
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let proxy = try await TestProxy(.socks5, login: login, names: ["tracker.invalid": nil])
        for (address, password) in [("", nil), ("ftp://127.0.0.1:1", nil), ("socks5://owner@127.0.0.1:\(proxy.port)", "wrong"), ("socks5://127.0.0.1:1", nil)] as [(String, String?)] {
            let uses = Mutex<Set<NetworkUse>>([])
            let leecher = try TestClient { everythingOn(&$0, address) } environment: {
                $0.proxyPassword = { password }
                $0.network = .loopback { ["127.0.0.1", "tracker.invalid"].contains($0) }
                $0.configureSession = { _ in }
                $0.network.observe = { use in uses.withLock { _ = $0.insert(use) } }
                $0.dht = DHTConfiguration(routers: [])
            }
            let job = try await leecher.job(fixture)
            _ = leecher.client.start(job, resume: false)
            let session = try #require(leecher.client.session(job.id))
            await eventually { await leecher.client.torrentSnapshot(job.id)?.phase == .downloading }
            await session.addPeers([PeerAddress(host: "127.0.0.1", port: port)!], .tracker)
            await eventually { await leecher.client.torrentSnapshot(job.id)?.trackers.allSatisfy { if case .failed = $0.status { true } else { false } } == true }
            await eventually { await session.known.values.allSatisfy { $0.failures > 0 } }
            #expect(await session.readyPorts.isEmpty)
            #expect(uses.withLock { $0.allSatisfy { if case .connection(_, let to) = $0 { to == 1 || to == proxy.port } else { $0 == .trackerSession } } })
            await leecher.client.shutDown()
        }
        #expect(tracker.announces().isEmpty && proxy.requests.isEmpty && proxy.refusals > 0)
        await seeder.client.shutDown()
    }

    @Test func T67_turningTheProxyOnMovesARunningTorrent() async throws {
        let proxy = try await TestProxy(.socks5)
        let fixture = TorrentFixture.single("t67c.bin", size: 8 * mebibyte, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient { $0.torrentUTPEnabled = true } environment: { $0.tracker = FakeTracker.peers { [] } }
        let seeding = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let isLate = Atomic(false)
        let late = Mutex<Set<NetworkUse>>([])
        let leecher = try TestClient { everythingOn(&$0, "socks5://127.0.0.1:\(proxy.port)", isUsed: false) } environment: {
            $0.tracker = FakeTracker.peers { [port] }
            $0.dht = DHTConfiguration(routers: [])
            $0.multicast = { QuietMulticast() }
            $0.network.observe = { use in if isLate.load(ordering: .sequentiallyConsistent) { late.withLock { _ = $0.insert(use) } } }
        }
        let job = try await leecher.job(fixture) { $0.speedLimit = 1 << 20 }
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await !session.readyPorts.isEmpty }
        #expect(leecher.client.portStatus.listening != nil && proxy.requests.isEmpty)

        // From the moment the setting is changed.
        await leecher.changeSettings {
            $0.torrentUseProxy = true
            isLate.store(true, ordering: .sequentiallyConsistent)
        }
        #expect(leecher.client.portStatus.listening == nil)
        await leecher.client.setLimits(global: nil, perJob: [:])
        let other = try #require(seeder.client.session(seeding.job.id))
        await eventually {
            let remotes = await other.readyPorts
            return !remotes.isEmpty && Set(remotes).isSubset(of: proxy.outgoingPorts) || log.finished != nil
        }
        await log.finish()
        #expect(late.withLock { $0 } == [.connection(host: "127.0.0.1", port: proxy.port)], "\(late.withLock { $0 })")
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test(arguments: [true, false]) func T67_anHTTPProxyCarriesTrackersOnly(_ hasLogin: Bool) async throws {
        let tracker = try await TorrentTracker.start()
        let port = try #require(URLComponents(string: tracker.httpURL)?.port)
        let proxy = try await TestProxy(.http, login: hasLogin ? login : nil, names: ["tracker.invalid": nil])
        let fixture = TorrentFixture.single("t67d.bin", size: mebibyte, trackers: [["http://tracker.invalid:\(port)/announce"], [tracker.udpURL]])
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let seeding = try await seeder.seed(fixture)
        let seederPort = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { $0.proxy = "http://\(hasLogin ? "owner@" : "")127.0.0.1:\(proxy.port)"; $0.torrentUseProxy = true } environment: {
            $0.network = .loopback { ["127.0.0.1", "tracker.invalid"].contains($0) }
            $0.configureSession = { _ in }
            $0.proxyPassword = { login.password }
        }
        let job = try await leecher.job(fixture, seedPolicy: .forever)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { Set(tracker.announces().map(\.protocol)).count == 2 }
        #expect(leecher.client.portStatus.listening != nil)
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: seederPort)!], .tracker)
        let other = try #require(seeder.client.session(seeding.job.id))
        await eventually { await !other.peerPorts.isEmpty || log.finished != nil }
        await eventually { log.finished != nil }
        #expect(Set(proxy.requests.map(\.host)) == ["tracker.invalid"] && proxy.refusals == 0)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    /// Web seeds use the download engine, which has the same proxy.
    @Test func T67_webSeedsGoThroughSOCKS() async throws {
        let server = try await RangeServer.start()
        let proxy = try await TestProxy(.socks5, login: login, names: ["seed.invalid": nil])
        var address = try #require(URLComponents(url: server.url("web.bin", size: 2 * mebibyte, seed: 5), resolvingAgainstBaseURL: false))
        address.host = "seed.invalid"
        let fixture = TorrentFixture.single("web.bin", size: 2 * mebibyte, seed: 5).with(["url-list": TorrentFixture.list([try #require(address.string)])])
        var settings = Settings()
        everythingOn(&settings, "socks5://\(login.user)@127.0.0.1:\(proxy.port)")
        let secrets = MemorySecretStore()
        try secrets.set(login.password, for: .proxyPassword)
        let engine = DownloadEngine(environment: EngineEnvironment(
            resumeStore: MemoryResumeStore(), secrets: secrets, hostProfiles: MemoryHostProfileStore(), settings: { EngineSettings(Settings()) },
            sessionFactory: SessionFactory { URLSession(configuration: $0, delegate: $1, delegateQueue: $2) }).forTorrents { [settings] in settings })
        let leecher = try TestClient { $0 = settings.with(paths: $0) } environment: {
            $0.network = .loopback { ["127.0.0.1", "seed.invalid"].contains($0) }
            $0.webSeeds = EngineWebSeeds(engine: engine)
            $0.proxyPassword = { login.password }
        }
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(proxy.requests.allSatisfy { $0.host == "seed.invalid" && $0.isName } && !proxy.requests.isEmpty && proxy.refusals == 0)
        await leecher.client.shutDown()
    }

    /// Every place that opens a socket is known, and asks whether it may. Whoever adds one has to come here.
    @Test func T67_socketsAreOpenedInKnownPlacesOnly() throws {
        var folder = URL(filePath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() }
        folder.append(path: "Sources/MacDMTorrent")
        let signs = ["NWConnection(", "NWListener(", "NWConnectionGroup(", " socket(", ".socket(", "URLSession(", "sendto(", "getaddrinfo(", "NWBrowser("]
        var found: [String: Int] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) where name.hasSuffix(".swift") {
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            let count = text.split(separator: "\n").count { line in signs.contains { line.contains($0) } && !line.contains("///") }
            if count > 0 { found[name] = count }
        }
        #expect(found == [
            "Connections.swift": 1,  // The listener: closed.
            "DHTService.swift": 1,  // Router names: the DHT is off.
            "InternetAddress.swift": 1,  // Sends nothing, and is not asked.
            "LiveMulticast.swift": 1,  // Asks `allowsDatagrams`.
            "Proxy.swift": 1,  // To the proxy.
            "RouterLink.swift": 1, "UPnP.swift": 2,  // Port forwarding: off.
            "Tracker.swift": 1,  // Has the proxy in its configuration.
            "Transport.swift": 1,  // `ProxiedConnector` decides.
            "UDPPort.swift": 2, "UDPTracker.swift": 1,  // Ask `allowsDatagrams`.
        ])
    }

    @Test func theProxySettingIsReadAsMeant() {
        func proxy(_ text: String, used: Bool = true) -> TorrentProxy {
            var settings = Settings()
            settings.torrentUseProxy = used
            settings.proxy = text
            return TorrentProxy(settings) { "pw" }
        }
        #expect(proxy("socks5://h:1", used: false) == .none)
        #expect(proxy("socks5://h") == .socks(ProxyServer(host: "h", port: 1080, user: nil, password: nil)))
        #expect(proxy("socks5://u@[::1]:9") == .socks(ProxyServer(host: "::1", port: 9, user: "u", password: "pw")))
        #expect(proxy("https://u@h") == .http(ProxyServer(host: "h", port: 443, user: "u", password: "pw")))
        for bad in ["", "h:1", "socks4://h:1", "socks5://", "socks5://h:0", "socks5://h:70000"] { #expect(proxy(bad) == .unusable, "\(bad)") }
        #expect(!"\(proxy("socks5://u@h"))".contains("pw"))
    }
}

private extension Settings {
    func with(paths: Settings) -> Settings {
        var result = self
        result.downloadDirectory = paths.downloadDirectory
        result.torrentPort = 0
        return result
    }
}
