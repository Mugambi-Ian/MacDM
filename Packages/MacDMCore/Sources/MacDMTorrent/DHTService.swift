import Foundation
import Synchronization

/// A well-known node that newcomers may ask for their first neighbours.
struct DHTRouter: Sendable, Hashable {
    var host: String
    var port: UInt16
}

/// How the DHT is set up. Tests and later packages change it through `TorrentEnvironment.dht`.
struct DHTConfiguration: Sendable {
    /// The only hosts MacDM contacts that the owner did not name (spec/13 section 8.1).
    static let publicRouters = ["router.bittorrent.com", "dht.transmissionbt.com", "router.utorrent.com"].map { DHTRouter(host: $0, port: 6_881) }

    /// nil: the public ones in the app, and none at all where only this Mac may be reached.
    var routers: [DHTRouter]?
    var makeNodeID: @Sendable () -> NodeID = { .random() }
    /// Host name to addresses. Only asked for hosts that the network policy allows.
    var resolve: @Sendable (DHTRouter, DHTFamily) async -> [PeerAddress] = { await SystemResolver.addresses(of: $0, $1) }

    func routers(for policy: NetworkPolicy) -> [DHTRouter] { routers ?? (policy.loopbackOnly ? [] : Self.publicRouters) }
}

/// Runs the DHT for all torrents: opens the port when the first one starts, closes it 10 minutes
/// after the last one ends, and keeps `dht.dat` (spec/13 section 8.1).
actor DHTService: QueueActor, PeerSourcing, DatagramHandler {
    static let tickInterval = Duration.milliseconds(500)
    static let lingerTime = Duration.seconds(10 * 60)
    static let saveInterval = Duration.seconds(10 * 60)
    /// Packets waiting for this actor. More are dropped at the socket.
    private static let maximumWaiting = 512

    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.dht")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    nonisolated let kind = PeerOrigin.dht

    private struct User {
        var port: @Sendable () -> UInt16?
        var found: @Sendable ([PeerAddress]) -> Void
    }

    private let family = DHTFamily.ipv4
    private let configuration: DHTConfiguration
    private let policy: NetworkPolicy
    private let time: TimeSource
    private let udp: UDPPort
    private let file: URL
    private let waiting = Atomic(0)
    private let openPort = Mutex<UInt16?>(nil)

    private var isEnabled: Bool
    private var wantedPort: UInt16
    private var users: [InfoHash: User] = [:]
    private var lingersUntil: Duration?
    private var isShutDown = false
    private(set) var node: DHTNode?
    /// The configured port the socket was opened for.
    private var openedFor: UInt16?
    private var change: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var nextSave = Duration.zero

    init(configuration: DHTConfiguration, policy: NetworkPolicy, time: TimeSource, udp: UDPPort, file: URL, isEnabled: Bool, port: UInt16) {
        self.configuration = configuration
        self.policy = policy
        self.time = time
        self.udp = udp
        self.file = file
        self.isEnabled = isEnabled
        wantedPort = port
    }

    // MARK: PeerSourcing

    /// Asked of the socket, because uTP may move it.
    nonisolated var nodePort: UInt16? { openPort.withLock { $0 } == nil ? nil : udp.openPort }

    nonisolated func start(_ infoHash: InfoHash, port: @escaping @Sendable () -> UInt16?, found: @escaping @Sendable ([PeerAddress]) -> Void) {
        post { service in
            let user = User(port: port, found: found)
            service.users[infoHash] = user
            service.lingersUntil = nil
            service.add(infoHash, user)
            service.update()
        }
    }

    nonisolated func stop(_ infoHash: InfoHash) {
        post { service in
            guard service.users.removeValue(forKey: infoHash) != nil else { return }
            for hash in infoHash.wireHashes { service.node?.removeTorrent(NodeID(hash)) }
            if service.users.isEmpty { service.lingersUntil = service.time.now() + Self.lingerTime }
        }
    }

    nonisolated func refresh(_ infoHash: InfoHash) {
        post { service in
            for hash in infoHash.wireHashes { service.node?.lookUpSoon(NodeID(hash), service.time.now()) }
        }
    }

    nonisolated func nodeOffered(_ address: PeerAddress) { post { $0.node?.offer(address, $0.time.now()) } }

    private func add(_ infoHash: InfoHash, _ user: User) {
        for hash in infoHash.wireHashes { node?.addTorrent(NodeID(hash), port: user.port, found: user.found, time.now()) }
    }

    // MARK: DatagramHandler

    /// Every DHT message is a bencoded dictionary.
    nonisolated func accepts(_ packet: Data) -> Bool { packet.first == UInt8(ascii: "d") }

    nonisolated func receive(_ packet: Data, from address: PeerAddress) {
        guard packet.count <= DHTMessage.maximumPacket, waiting.load(ordering: .relaxed) < Self.maximumWaiting else { return }
        waiting.wrappingAdd(1, ordering: .relaxed)
        post { service in
            service.waiting.wrappingSubtract(1, ordering: .relaxed)
            service.node?.receive(packet, from: address, service.time.now())
        }
    }

    // MARK: Opening and closing

    func apply(isEnabled: Bool, port: UInt16) {
        self.isEnabled = isEnabled
        wantedPort = port
        update()
    }

    /// Saves and closes. Returns when both are done.
    func shutDown() async {
        isShutDown = true
        update()
        await change?.value
    }

    private var portToOpen: UInt16? {
        guard isEnabled, !isShutDown, !users.isEmpty || lingersUntil.map({ time.now() < $0 }) ?? false else { return nil }
        return wantedPort
    }

    private func update() {
        guard change == nil, portToOpen != openedFor else { return }
        change = Task {
            while self.portToOpen != self.openedFor { await self.move(to: self.portToOpen) }
            self.change = nil
        }
    }

    private func move(to port: UInt16?) async {
        guard let port else {
            openedFor = nil
            openPort.withLock { $0 = nil }
            ticker?.cancel()
            ticker = nil
            save()
            node = nil
            await udp.unregister(self)
            return
        }
        openedFor = port
        // Another program may have the port; the DHT works on any.
        var opened = try? await (node == nil ? udp.register(self, port: port) : udp.rebind(port))
        if opened == nil, port != 0 { opened = try? await udp.register(self, port: 0) }
        openPort.withLock { $0 = opened }
        if node == nil { startNode() }
    }

    private func startNode() {
        let saved = DHTFile(file, family: family)
        let now = time.now()
        let (udp, policy) = (udp, policy)
        node = DHTNode(family: family, id: saved?.id ?? configuration.makeNodeID(), known: saved?.contacts ?? [], now: now,
                       isAllowed: { policy.allowsPeer($0) }, askForRouters: { [weak self] in self?.post { $0.findRouters() } },
                       send: { packet, address in udp.post { $0.send(packet, to: address) } })
        for (hash, user) in users { add(hash, user) }
        nextSave = now + Self.saveInterval
        ticker = Task { [weak self, time] in
            while self != nil {
                await self?.tick()
                guard (try? await time.sleep(Self.tickInterval)) != nil else { return }
            }
        }
    }

    private func tick() {
        guard let node else { return }
        let now = time.now()
        node.tick(now)
        if now >= nextSave {
            nextSave = now + Self.saveInterval
            save()
        }
        if let lingersUntil, now >= lingersUntil {
            self.lingersUntil = nil
            update()
        }
    }

    private func findRouters() {
        let routers = configuration.routers(for: policy).filter { policy.allowsHost($0.host) }
        let (family, resolve) = (family, configuration.resolve)
        Task {
            let found = await withTaskGroup(of: [PeerAddress].self) { group in
                for router in routers { group.addTask { await resolve(router, family) } }
                return await group.reduce(into: []) { $0 += $1.prefix(4) }
            }
            node?.routersFound(found, time.now())
        }
    }

    /// Without good nodes the file keeps the ones from last time: we may just be offline.
    private func save() {
        guard let node else { return }
        var contacts = node.table.saved(limit: DHTFile.maximumNodes, time.now())
        if contacts.isEmpty { contacts = DHTFile(file, family: family)?.contacts ?? [] }
        // Losing the nodes only means a slower start next time.
        try? DHTFile(id: node.id, contacts: contacts).save(to: file, family: family)
    }
}

/// Host names through the system's resolver.
enum SystemResolver {
    static func addresses(of router: DHTRouter, _ family: DHTFamily) async -> [PeerAddress] {
        if let literal = PeerAddress(host: router.host, port: router.port) { return [literal] }
        return await withCheckedContinuation { continuation in
            // Blocks for as long as the name servers take.
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: look(up: router, family)) }
        }
    }

    private static func look(up router: DHTRouter, _ family: DHTFamily) -> [PeerAddress] {
        var hints = addrinfo()
        hints.ai_family = family == .ipv4 ? AF_INET : AF_INET6
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(router.host, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var result: [PeerAddress] = []
        var next = list
        while let entry = next?.pointee {
            next = entry.ai_next
            guard let raw = UnsafeRawPointer(entry.ai_addr) else { continue }
            let address: PeerAddress? = switch entry.ai_family {
            case AF_INET: withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in.self).sin_addr) { PeerAddress(ip: Array($0), port: router.port) }
            case AF_INET6: withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { PeerAddress(ip: Array($0), port: router.port) }
            default: nil
            }
            if let address { result.append(address) }
        }
        return result
    }
}
