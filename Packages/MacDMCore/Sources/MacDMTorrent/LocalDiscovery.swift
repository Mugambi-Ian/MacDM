import Foundation
import Synchronization

/// One message of local peer discovery (BEP 14).
struct LocalAnnouncement: Sendable, Equatable {
    /// So that one packet is enough on every network.
    static let maximumPacket = 1_400
    static let port: UInt16 = 6_771
    /// Hashes that fit into a packet beside the longest header.
    static let maximumHashes = 20

    static func group(_ family: DHTFamily) -> PeerAddress {
        family == .ipv4 ? PeerAddress(ip: [239, 192, 152, 143], port: port)!
            : PeerAddress(ip: [0xFF, 0x15] + [UInt8](repeating: 0, count: 10) + [0xEF, 0xC0, 0x98, 0x8F], port: port)!
    }

    /// Where the sender takes connections.
    var port: UInt16
    var infoHashes: [Digest20]
    /// Tells the sender's own messages from others.
    var cookie: String?

    init(port: UInt16, infoHashes: [Digest20], cookie: String? = nil) {
        self.port = port
        self.infoHashes = infoHashes
        self.cookie = cookie
    }

    func encoded(for family: DHTFamily) -> Data {
        var text = "BT-SEARCH * HTTP/1.1\r\nHost: \(family == .ipv4 ? "239.192.152.143" : "[ff15::efc0:988f]"):\(Self.port)\r\nPort: \(port)\r\n"
        for hash in infoHashes { text += "Infohash: \(hash.hex)\r\n" }
        if let cookie { text += "cookie: \(cookie)\r\n" }
        return Data((text + "\r\n\r\n").utf8)
    }

    /// nil when it is not one, or names no port or torrent.
    init?(_ packet: Data) {
        guard packet.count <= Self.maximumPacket, let text = String(bytes: packet, encoding: .utf8) else { return nil }
        // "\r\n" is one Character.
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\r\n" || $0 == "\n" }
        guard lines.first == "BT-SEARCH * HTTP/1.1" else { return nil }
        var port: UInt16?
        infoHashes = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "port": port = UInt16(value)
            case "infohash": if let hash = Digest20(hex: value), infoHashes.count < Self.maximumHashes { infoHashes.append(hash) }
            case "cookie": cookie = value
            default: break
            }
        }
        guard let port, port != 0, !infoHashes.isEmpty else { return nil }
        self.port = port
    }
}

/// Sends to and hears the two multicast groups. The real one is `LiveMulticast`; tests connect clients
/// in one process, so that nothing leaves this Mac.
protocol MulticastChannel: AnyObject, Sendable {
    /// `receive` gets packets from devices on this network only, on any queue. Opening again joins the
    /// groups on the networks there are now.
    func open(_ receive: @escaping @Sendable (Data, PeerAddress) -> Void)
    func send(_ packet: Data, _ family: DHTFamily)
    func close()
}

/// Finds other clients with the same torrents on the local network (BEP 14, spec/13 section 20.3).
actor LocalDiscovery: QueueActor, PeerSourcing {
    static let interval = Duration.seconds(5 * 60)
    /// Between two announcements of one torrent, whatever the owner or the network does.
    static let minimumInterval = Duration.seconds(60)
    /// Packets that are looked at in one second.
    static let maximumPerSecond = 100

    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.local-discovery")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    nonisolated let kind = PeerOrigin.local

    private struct User {
        var port: @Sendable () -> UInt16?
        var found: @Sendable ([PeerAddress]) -> Void
        var next: Duration
    }

    private let channel: any MulticastChannel
    private let policy: NetworkPolicy
    private let time: TimeSource
    private let cookie: String
    private let waiting = Atomic(0)

    private var isEnabled: Bool
    private var isOpen = false
    private var isShutDown = false
    private var users: [InfoHash: User] = [:]
    /// Also of torrents that have stopped, so that starting again does not repeat it too soon.
    private var announced: [InfoHash: Duration] = [:]
    private var ticker: Task<Void, Never>?
    private var second = Duration.zero
    private var packetsThisSecond = 0

    init(channel: any MulticastChannel, policy: NetworkPolicy, time: TimeSource, isEnabled: Bool) {
        self.channel = channel
        self.policy = policy
        self.time = time
        self.isEnabled = isEnabled
        cookie = String(UInt64.random(in: .min ... .max), radix: 16)
    }

    // MARK: PeerSourcing

    nonisolated func start(_ infoHash: InfoHash, port: @escaping @Sendable () -> UInt16?, found: @escaping @Sendable ([PeerAddress]) -> Void) {
        post { service in
            service.users[infoHash] = User(port: port, found: found, next: service.earliest(infoHash))
            service.update()
        }
    }

    nonisolated func stop(_ infoHash: InfoHash) {
        post { service in
            service.users[infoHash] = nil
            service.update()
        }
    }

    nonisolated func refresh(_ infoHash: InfoHash) { post { $0.users[infoHash]?.next = $0.earliest(infoHash) } }
    nonisolated func nodeOffered(_ address: PeerAddress) {}

    // MARK: Control

    func apply(isEnabled: Bool) {
        self.isEnabled = isEnabled
        update()
    }

    /// Joins the groups on the new network and says hello there.
    func networkDidChange() {
        guard isOpen else { return }
        channel.close()
        isOpen = false
        for hash in users.keys { users[hash]?.next = earliest(hash) }
        update()
    }

    func shutDown() {
        isShutDown = true
        users = [:]
        update()
    }

    private func earliest(_ hash: InfoHash) -> Duration { max(time.now(), announced[hash].map { $0 + Self.minimumInterval } ?? .zero) }

    private func update() {
        let shouldRun = isEnabled && !isShutDown && !users.isEmpty
        guard shouldRun != isOpen else { return }
        isOpen = shouldRun
        guard shouldRun else {
            ticker?.cancel()
            ticker = nil
            return channel.close()
        }
        channel.open { [weak self] packet, address in self?.arrived(packet, address) }
        ticker?.cancel()
        ticker = Task { [weak self, time] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                guard (try? await time.sleep(.seconds(1))) != nil else { return }
            }
        }
    }

    // MARK: Announcing

    private func tick() {
        guard isOpen else { return }
        let now = time.now()
        announced = announced.filter { now - $0.value < Self.minimumInterval }
        var due: [UInt16: [Digest20]] = [:]
        for (hash, user) in users where user.next <= now {
            // Asked again in a second while nobody listens yet.
            guard let port = user.port() else { continue }
            users[hash]?.next = now + Self.interval
            announced[hash] = now
            due[port, default: []] += hash.wireHashes
        }
        for (port, hashes) in due {
            for start in stride(from: 0, to: hashes.count, by: LocalAnnouncement.maximumHashes) {
                let part = Array(hashes[start..<min(start + LocalAnnouncement.maximumHashes, hashes.count)])
                let message = LocalAnnouncement(port: port, infoHashes: part, cookie: cookie)
                for family in DHTFamily.allCases { channel.send(message.encoded(for: family), family) }
            }
        }
    }

    // MARK: Hearing others

    private nonisolated func arrived(_ packet: Data, _ address: PeerAddress) {
        guard packet.count <= LocalAnnouncement.maximumPacket, waiting.load(ordering: .relaxed) < Self.maximumPerSecond else { return }
        waiting.wrappingAdd(1, ordering: .relaxed)
        post { service in
            service.waiting.wrappingSubtract(1, ordering: .relaxed)
            service.receive(packet, address)
        }
    }

    private func receive(_ packet: Data, _ address: PeerAddress) {
        let now = time.now()
        if now - second >= .seconds(1) {
            second = now
            packetsThisSecond = 0
        }
        packetsThisSecond += 1
        guard isOpen, packetsThisSecond <= Self.maximumPerSecond, let message = LocalAnnouncement(packet), message.cookie != cookie,
              let peer = PeerAddress(ip: address.ip, port: message.port), policy.allowsPeer(peer)
        else { return }
        for (hash, user) in users where !message.infoHashes.allSatisfy({ !hash.wireHashes.contains($0) }) { user.found([peer]) }
    }
}
