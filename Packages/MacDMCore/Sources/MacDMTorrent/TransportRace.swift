import Foundation
import MacDMModels
import Synchronization

/// Which transports an outgoing connection may use.
enum DialingWay: Sendable {
    /// uTP and TCP at the same time.
    case together
    /// For peers said to support uTP: TCP only follows when uTP does not get through.
    case utpFirst
    /// For hole punching.
    case onlyUTP
}

/// Reaches one peer over uTP and TCP and keeps the connection whose peer handshake is complete first
/// (spec/13 section 14.5).
///
/// Both connect at once, but only the first to be connected sends our handshake. The other one does so
/// when the first fails or takes too long. Two handshakes at once would make the peer see a duplicate
/// and drop one of them, perhaps not the one dropped here.
final class RacingStream: ByteStream {
    /// uTP alone, before TCP is tried as well.
    static let headStart = Duration.seconds(2)
    /// How long the first to connect keeps the other one waiting.
    static let patience = Duration.seconds(3)
    /// How long uTP may still take after TCP has failed. A host that refuses TCP rarely answers uTP.
    static let graceAfterTCP = Duration.seconds(4)
    static let handshakeTimeout = Duration.seconds(10)

    private struct State {
        var winner: DialedStream?
        /// Read already: the peer's handshake.
        var handshake = Data()
        var hasLeader = false
        var task: Task<Void, Never>?
        var isClosed = false
    }

    let remote: PeerAddress
    private let utp: DialedStream
    private let tcp: DialedStream
    private let prefersUTP: Bool
    private let time: TimeSource
    private let state = Mutex(State())

    init(utp: DialedStream, tcp: DialedStream, prefersUTP: Bool, time: TimeSource) {
        remote = tcp.remote
        self.utp = utp
        self.tcp = tcp
        self.prefersUTP = prefersUTP
        self.time = time
    }

    private var stream: DialedStream { state.withLock { $0.winner } ?? tcp }
    var transport: TorrentProgress.PeerRow.Transport { stream.transport }
    var isEncrypted: Bool { stream.isEncrypted }

    /// Calls back when the peer's handshake is there to be read.
    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        let task = Task {
            let error = await race()
            // Also those that were never opened.
            for stream in [utp, tcp] where error != nil || stream !== self.stream { stream.close() }
            completion(error)
        }
        let isClosed = state.withLock { state in
            state.task = task
            return state.isClosed
        }
        if isClosed { task.cancel() }
    }

    private enum Step: Sendable { case handshake(DialedStream, Data), failed(DialedStream), headStartOver, graceOver }

    private func race() async -> (any Error)? {
        let leaderFailed = Signal()
        for stream in [utp, tcp] {
            stream.waitBeforeGreeting { [self] in
                let isFirst = state.withLock { state in
                    defer { state.hasLeader = true }
                    return !state.hasLeader
                }
                if !isFirst { await time.limit(Self.patience) { await leaderFailed.wait() } }
                return !Task.isCancelled
            }
        }
        return await withTaskGroup(of: Step?.self) { group in
            func start(_ stream: DialedStream) {
                group.addTask { [self] in
                    guard await stream.openNow() == nil else { return .failed(stream) }
                    let data = await greeting(from: stream)
                    return PeerHandshake(data) == nil ? .failed(stream) : .handshake(stream, data)
                }
            }
            func wait(_ duration: Duration, _ step: Step) {
                group.addTask { [time] in (try? await time.sleep(duration)) == nil ? nil : step }
            }
            defer { group.cancelAll() }
            start(utp)
            var hasStartedTCP = !prefersUTP
            if prefersUTP { wait(Self.headStart, .headStartOver) } else { start(tcp) }
            var running = 2
            while let step = await group.next() {
                switch step {
                case nil: continue
                case .handshake(let stream, let data)?:
                    let isClosed = state.withLock { state in
                        state.winner = stream
                        state.handshake = data
                        return state.isClosed
                    }
                    return isClosed ? CancellationError() : nil
                case .failed(let stream)?:
                    stream.close()
                    leaderFailed.fire()
                    running -= 1
                    guard running > 0 else { return POSIXError(.ECONNREFUSED) }
                    if stream === tcp { wait(Self.graceAfterTCP, .graceOver) } else if !hasStartedTCP {
                        hasStartedTCP = true
                        start(tcp)
                    }
                case .headStartOver?:
                    if !hasStartedTCP {
                        hasStartedTCP = true
                        start(tcp)
                    }
                case .graceOver?:
                    // Unless it is connected and only waits for the handshake.
                    if utp.isConnecting { utp.close() }
                }
            }
            return CancellationError()
        }
    }

    private func greeting(from stream: DialedStream) async -> Data {
        let result = Mutex(Data())
        await time.limit(Self.handshakeTimeout) {
            let data = await withCallback(orWhenCancelled: Data()) { done in
                stream.read(minimum: PeerHandshake.length, maximum: PeerHandshake.length) { data, _ in done(data) }
            }
            result.withLock { $0 = data }
        }
        return result.withLock { $0 }
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        let ready = state.withLock { state in
            let head = Data(state.handshake.prefix(maximum))
            state.handshake = Data(state.handshake.dropFirst(head.count))
            return head
        }
        if !ready.isEmpty, ready.count >= minimum { return completion(ready, false) }
        stream.read(minimum: max(1, minimum - ready.count), maximum: maximum - ready.count) { data, isAtEnd in completion(ready + data, isAtEnd) }
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) { stream.write(data, completion) }
    func finishWriting() { stream.finishWriting() }

    func close() {
        let task = state.withLock { state in
            state.isClosed = true
            return state.task
        }
        task?.cancel()
        utp.close()
        tcp.close()
    }
}

/// Happens once. Whoever waits afterwards does not wait.
private final class Signal: Sendable {
    private struct State {
        var hasFired = false
        var waiting: [@Sendable (Bool) -> Void] = []
    }
    private let state = Mutex(State())

    func fire() {
        let waiting = state.withLock { state in
            state.hasFired = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for resume in waiting { resume(true) }
    }

    func wait() async {
        _ = await withCallback(orWhenCancelled: false) { done in
            let hasFired = state.withLock { state in
                if !state.hasFired { state.waiting.append(done) }
                return state.hasFired
            }
            if hasFired { done(true) }
        }
    }
}
