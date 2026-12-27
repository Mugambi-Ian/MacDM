import Foundation
import MacDMModels

/// All uTP connections on the torrent port (spec/13 section 14). Shares the socket's queue, so that a
/// packet is handled where it is read.
actor UTPService: QueueActor, DatagramHandler, StreamConnecting {
    /// The same as for TCP (spec/13 section 6.10).
    static let maximumAcceptedPerSecond = PeerListener.maximumPerSecond
    /// Accepted, but no data has come yet: a flood of SYNs from invented addresses ends here.
    static let maximumUnproven = PeerListener.maximumPending
    static let maximumConnections = 1_000
    /// Answers to packets that belong to no connection.
    static let maximumResetsPerSecond = 20
    /// Receive buffers of all connections together, roughly.
    static let maximumBuffered = 64 * 1024 * 1024
    static let smallestBuffer = 128 * 1024

    /// Finds the connection of a packet. Hosts choose their ids themselves, so the address belongs to it.
    private struct Route: Hashable {
        var address: PeerAddress
        /// Our receive id.
        var id: UInt16
    }

    private struct Entry {
        var connection: UTPConnection
        var route: Route
    }

    nonisolated let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let udp: UDPPort
    private let policy: NetworkPolicy
    private let time: TimeSource
    /// Takes incoming connections, not opened yet.
    private let accept: @Sendable (UTPStream) -> Void

    private var isEnabled = false
    private var accepts = false
    private var isRegistered = false
    /// The configured or listening port.
    private var port: UInt16 = 0
    /// By the number of the stream, which outlives the connection while there is something to read.
    private var entries: [Int: Entry] = [:]
    private var routes: [Route: Int] = [:]
    /// Streams that nobody holds any more; their connections may still linger.
    private var closed: Set<Int> = []
    private var counter = 0
    private var acceptedAt: [Duration] = []
    private var resetsAt: [Duration] = []
    private var toAcknowledge: Set<Int> = []
    private var isFlushing = false
    private var wakesAt: Duration?
    private var timer: Task<Void, Never>?

    init(udp: UDPPort, policy: NetworkPolicy, time: TimeSource, accept: @escaping @Sendable (UTPStream) -> Void) {
        self.udp = udp
        self.policy = policy
        self.time = time
        self.accept = accept
        queue = udp.queue
    }

    /// Connections that are not over.
    var connectionCount: Int { routes.count }
    /// For tests.
    var connections: [UTPConnection] { routes.values.compactMap { entries[$0]?.connection } }

    // MARK: The port

    /// Follows the settings. `port` is that of the TCP listener, because peers are told only one.
    /// `accepts`: take incoming connections. Those that exist go on when uTP is turned off.
    func apply(isEnabled: Bool, accepts: Bool, port: UInt16) {
        self.isEnabled = isEnabled
        self.accepts = accepts
        self.port = port
        updatePort()
    }

    private func updatePort() {
        let (port, isNeeded) = (port, isEnabled || !routes.isEmpty)
        guard isNeeded || isRegistered else { return }
        isRegistered = udp.assumeIsolated { udp in
            guard isNeeded else {
                udp.unregister(self)
                return false
            }
            do {
                let opened = try udp.register(self, port: port)
                if port != 0, opened != port { try udp.rebind(port) }
                return true
            } catch {
                // Another program has it. Outgoing connections work from any port.
                return (try? udp.register(self, port: 0)) != nil
            }
        }
    }

    /// Resets what is left and lets go of the port.
    func shutDown() {
        isEnabled = false
        accepts = false
        let now = time.now()
        for id in Array(routes.values) { run(id) { $0.abort(now, POSIXError(.ECONNABORTED)) } }
        timer?.cancel()
        timer = nil
        updatePort()
    }

    // MARK: Streams

    /// Opening it fails while uTP is off.
    nonisolated func stream(to address: PeerAddress) -> (any ByteStream)? {
        policy.allowsPeer(address) ? UTPStream(to: address, service: self) : nil
    }

    /// Makes the connection of an outgoing stream. nil when there is no room or no port.
    fileprivate func connect(to address: PeerAddress) -> Int? {
        guard isEnabled, routes.count < Self.maximumConnections else { return nil }
        if !isRegistered { updatePort() }
        guard isRegistered else { return nil }
        for _ in 0..<16 {
            let id = UInt16.random(in: .min ... .max)
            // Both ids free, so that a reset, which may carry either, has one meaning.
            guard (-1...2).allSatisfy({ routes[Route(address: address, id: id &+ UInt16(bitPattern: Int16($0)))] == nil }) else { continue }
            return add(UTPConnection(connectionID: id, now: time.now()), address)
        }
        return nil
    }

    private func add(_ connection: UTPConnection, _ address: PeerAddress) -> Int {
        counter += 1
        let route = Route(address: address, id: connection.receiveID)
        entries[counter] = Entry(connection: connection, route: route)
        routes[route] = counter
        shareBuffers()
        return counter
    }

    private func shareBuffers() {
        let share = min(UTPConnection.maximumReceiveBuffer, max(Self.smallestBuffer, Self.maximumBuffered / max(1, routes.count)))
        guard entries.values.contains(where: { $0.connection.receiveCapacity != share }) else { return }
        for entry in entries.values { entry.connection.receiveCapacity = share }
    }

    /// Runs `body` and then does what it led to. False when there is no such connection.
    @discardableResult
    fileprivate func run(_ id: Int, _ body: (UTPConnection) -> Void) -> Bool {
        guard let entry = entries[id] else { return false }
        let connection = entry.connection
        body(connection)
        if !connection.outgoing.isEmpty {
            let packets = connection.outgoing
            connection.outgoing = []
            let address = entry.route.address
            udp.assumeIsolated { udp in for packet in packets { udp.send(packet, to: address) } }
        }
        if !connection.callbacks.isEmpty {
            let callbacks = connection.callbacks
            connection.callbacks = []
            for callback in callbacks { callback() }
        }
        if connection.state == .over {
            if routes[entry.route] == id {
                routes[entry.route] = nil
                shareBuffers()
                if routes.isEmpty, !isEnabled { updatePort() }
            }
            if closed.remove(id) != nil { entries[id] = nil }
        } else {
            if connection.needsAcknowledgement { acknowledgeSoon(id) }
            if let deadline = connection.deadline { wake(at: deadline) }
        }
        return true
    }

    /// The stream is gone. The connection may still have to say goodbye.
    fileprivate func forget(_ id: Int) {
        let now = time.now()
        closed.insert(id)
        run(id) { $0.close(now) }
    }

    // MARK: Packets

    nonisolated func accepts(_ packet: Data) -> Bool { UTPPacket.looksValid(packet) }

    nonisolated func receive(_ packet: Data, from address: PeerAddress) { assumeIsolated { $0.received(packet, address) } }

    private func received(_ data: Data, _ address: PeerAddress) {
        guard let packet = UTPPacket(data) else { return }
        let now = time.now()
        switch packet.kind {
        case .syn:
            if let id = routes[Route(address: address, id: packet.connectionID &+ 1)] {
                run(id) { $0.receive(packet, now) }
            } else {
                welcome(packet, address, now)
            }
        case .reset:
            // It carries our receive id, or, from a host that knows no such connection, the id we send with.
            for id in [packet.connectionID, packet.connectionID &- 1, packet.connectionID &+ 1] {
                guard let number = routes[Route(address: address, id: id)], let connection = entries[number]?.connection,
                      id == packet.connectionID || connection.sendID == packet.connectionID
                else { continue }
                run(number) { $0.receive(packet, now) }
                return
            }
        case .data, .fin, .state:
            guard let id = routes[Route(address: address, id: packet.connectionID)] else {
                // Tells a host that we have forgotten, but never answers an answer.
                if packet.kind != .state { refuse(packet, address, now) }
                return
            }
            run(id) { $0.receive(packet, now) }
        }
    }

    private func welcome(_ syn: UTPPacket, _ address: PeerAddress, _ now: Duration) {
        guard isEnabled, accepts, routes.count < Self.maximumConnections else { return }
        acceptedAt.removeAll { now - $0 >= .seconds(1) }
        guard acceptedAt.count < Self.maximumAcceptedPerSecond,
              connections.count(where: { !$0.isInitiator && !$0.hasReceivedData }) < Self.maximumUnproven,
              // The neighbour ids are ours when we have called the same host.
              [0, 2].allSatisfy({ routes[Route(address: address, id: syn.connectionID &+ $0)] == nil })
        else { return }
        acceptedAt.append(now)
        let id = add(UTPConnection(accepting: syn, sequence: .random(in: .min ... .max), now: now), address)
        run(id) { _ in }
        accept(UTPStream(from: address, id: id, service: self))
    }

    private func refuse(_ packet: UTPPacket, _ address: PeerAddress, _ now: Duration) {
        resetsAt.removeAll { now - $0 >= .seconds(1) }
        guard resetsAt.count < Self.maximumResetsPerSecond else { return }
        resetsAt.append(now)
        let reset = UTPPacket(kind: .reset, connectionID: packet.connectionID, timestamp: UTPConnection.microseconds(now),
                              sequence: .random(in: .min ... .max), acknowledgement: packet.sequence)
        udp.assumeIsolated { _ = $0.send(reset.encoded, to: address) }
    }

    /// Once the packets that are waiting in the socket have been read: one answer for all of them.
    private func acknowledgeSoon(_ id: Int) {
        toAcknowledge.insert(id)
        guard !isFlushing else { return }
        isFlushing = true
        post { service in
            service.isFlushing = false
            let ids = service.toAcknowledge
            service.toAcknowledge = []
            let now = service.time.now()
            for id in ids { service.run(id) { $0.acknowledgeIfNeeded(now) } }
        }
    }

    // MARK: Time

    /// One timer for all: for the earliest deadline it was told of.
    private func wake(at deadline: Duration) {
        if let wakesAt, wakesAt <= deadline { return }
        wakesAt = deadline
        timer?.cancel()
        let delay = max(deadline - time.now(), .milliseconds(1))
        timer = Task { [weak self, time] in
            guard (try? await time.sleep(delay)) != nil, !Task.isCancelled else { return }
            self?.post { $0.tick() }
        }
    }

    private func tick() {
        wakesAt = nil
        let now = time.now()
        // Each asks for its next deadline.
        for id in Array(routes.values) { run(id) { $0.tick(now) } }
    }
}

/// One end of a uTP connection, as the peer protocol sees it.
final class UTPStream: ByteStream {
    let remote: PeerAddress
    let transport = TorrentProgress.PeerRow.Transport.utp
    private let service: UTPService
    /// nil: outgoing and not opened, or refused. Touched only on the service's queue.
    private nonisolated(unsafe) var id: Int?
    private nonisolated(unsafe) var isClosed = false

    fileprivate init(to address: PeerAddress, service: UTPService) {
        remote = address
        self.service = service
    }

    fileprivate init(from address: PeerAddress, id: Int, service: UTPService) {
        remote = address
        self.service = service
        self.id = id
    }

    deinit {
        // Usually closed long ago.
        guard let id, !isClosed else { return }
        service.post { $0.forget(id) }
    }

    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        service.post { [self] service in
            guard !isClosed else { return completion(POSIXError(.ECONNABORTED)) }
            if id == nil { id = service.connect(to: remote) }
            guard let id, service.run(id, { $0.open(service.now, completion) }) else { return completion(POSIXError(.ENETUNREACH)) }
        }
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        service.post { [self] service in
            guard let id, !isClosed, service.run(id, { $0.read(minimum: minimum, maximum: maximum, service.now, completion) })
            else { return completion(Data(), true) }
        }
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        service.post { [self] service in
            guard let id, !isClosed, service.run(id, { $0.write(data, service.now, completion) }) else { return completion(false) }
        }
    }

    func finishWriting() {
        service.post { [self] service in
            if let id, !isClosed { service.run(id) { $0.finishWriting(service.now) } }
        }
    }

    func close() {
        service.post { [self] service in
            guard !isClosed else { return }
            isClosed = true
            if let id { service.forget(id) }
        }
    }
}

extension UTPService {
    fileprivate var now: Duration { time.now() }
}
