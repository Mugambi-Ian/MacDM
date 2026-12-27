import Foundation
import Network
import Synchronization

/// Connection counts shared by all torrents (spec/13 section 6.9).
final class ConnectionBudget: Sendable {
    static let maximumHalfOpen = 20

    private struct State {
        var total = 0
        var halfOpen = 0
        var maximum: Int
    }

    private let state: Mutex<State>

    init(maximum: Int) { state = Mutex(State(maximum: maximum)) }

    var total: Int { state.withLock { $0.total } }
    func setMaximum(_ value: Int) { state.withLock { $0.maximum = max(1, value) } }

    func beginOutgoing() -> Bool {
        state.withLock {
            guard $0.total < $0.maximum, $0.halfOpen < Self.maximumHalfOpen else { return false }
            $0.total += 1
            $0.halfOpen += 1
            return true
        }
    }

    /// The attempt has connected or failed. A failed one also calls `end`.
    func outgoingSettled() { state.withLock { $0.halfOpen -= 1 } }

    func beginIncoming() -> Bool {
        state.withLock {
            guard $0.total < $0.maximum else { return false }
            $0.total += 1
            return true
        }
    }

    func end() { state.withLock { $0.total -= 1 } }
}

/// Ports as others see them. They differ behind a router that maps a port.
struct PortStatus: Sendable, Equatable {
    /// What the listener is bound to. nil: no incoming connections.
    var listening: UInt16?
    /// What trackers and peers are told, when a router maps another port to ours.
    var mapped: UInt16?
    /// The configured port, told to trackers when nothing listens, because they require one.
    var configured: UInt16

    var announced: UInt16 { mapped ?? listening ?? max(configured, 1) }
}

/// Accepts connections, reads their handshake, and passes them to the torrent they ask for.
actor PeerListener: QueueActor {
    static let maximumPerSecond = 10
    static let maximumPending = 50
    static let handshakeTimeout = Duration.seconds(10)

    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.listener")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// nil: refused. The handler takes over the stream.
    typealias Route = @Sendable (Digest20, any ByteStream, PeerHandshake) -> Bool

    private let policy: NetworkPolicy
    private let time: TimeSource
    private let networkQueue: DispatchQueue
    private let route: Route
    private var listener: NWListener?
    private var configured: UInt16?
    private(set) var port: UInt16?
    private(set) var isPortInUse = false
    private var starting: Task<Void, Never>?
    private var pending: [ObjectIdentifier: any ByteStream] = [:]
    private var recent: [Duration] = []

    init(policy: NetworkPolicy, time: TimeSource, networkQueue: DispatchQueue, route: @escaping Route) {
        self.policy = policy
        self.time = time
        self.networkQueue = networkQueue
        self.route = route
    }

    /// Listens on `wanted`; 0 picks a free port. Does nothing when already doing so.
    func listen(on wanted: UInt16) async {
        if let starting { await starting.value }
        guard configured != wanted || listener == nil else { return }
        stop()
        configured = wanted
        let task = Task { await self.open(wanted) }
        starting = task
        await task.value
        starting = nil
    }

    func stop() {
        listener?.cancel()
        listener = nil
        configured = nil
        port = nil
        isPortInUse = false
        for stream in pending.values { stream.close() }
        pending = [:]
    }

    private func open(_ wanted: UInt16) async {
        let endpoint = NWEndpoint.Port(rawValue: wanted) ?? .any
        guard let listener = try? NWListener(using: TCPStream.parameters(loopbackOnly: policy.loopbackOnly), on: endpoint) else {
            isPortInUse = true
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.post { $0.accept(connection) }
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: queue)
        for await state in states {
            switch state {
            case .ready:
                self.listener = listener
                port = listener.port?.rawValue
                return
            case .waiting, .failed, .cancelled:
                listener.cancel()
                isPortInUse = true
                return
            default: continue
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        let now = time.now()
        recent.removeAll { now - $0 >= .seconds(1) }
        guard recent.count < Self.maximumPerSecond, pending.count < Self.maximumPending,
              let remote = PeerAddress(connection.endpoint), policy.allowsPeer(remote)
        else {
            connection.cancel()
            return
        }
        recent.append(now)
        let stream = TCPStream(connection, remote: remote, queue: networkQueue)
        let id = ObjectIdentifier(stream)
        pending[id] = stream
        stream.open { [weak self] error in
            guard error == nil else {
                self?.post { $0.pending[id] = nil }
                return
            }
            stream.read(minimum: PeerHandshake.length, maximum: PeerHandshake.length) { [weak self] data, _ in
                self?.post { $0.shookHands(id, data) }
            }
        }
        Task { [weak self, time] in
            try? await time.sleep(Self.handshakeTimeout)
            self?.post { $0.pending.removeValue(forKey: id)?.close() }
        }
    }

    private func shookHands(_ id: ObjectIdentifier, _ data: Data) {
        guard let stream = pending.removeValue(forKey: id) else { return }
        guard let handshake = PeerHandshake(data), route(handshake.infoHash, stream, handshake) else { return stream.close() }
    }
}
