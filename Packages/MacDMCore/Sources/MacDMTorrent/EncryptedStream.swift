import Foundation
import MacDMModels
import Synchronization

private final class Waiter<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Never>?
        var early: Value?
        var isOver = false
    }
    private let state = Mutex(State())

    func finish(_ value: Value) {
        let continuation: CheckedContinuation<Value, Never>? = state.withLock { state in
            guard !state.isOver else { return nil }
            state.isOver = true
            if state.continuation == nil { state.early = value }
            return state.continuation.take()
        }
        continuation?.resume(returning: value)
    }

    func wait(_ continuation: CheckedContinuation<Value, Never>) {
        let early: Value? = state.withLock { state in
            if state.early == nil { state.continuation = continuation }
            return state.early
        }
        if let early { continuation.resume(returning: early) }
    }
}

/// Waits for a callback that is promised only while something is open: also ends, with `fallback`,
/// when the task is cancelled. Later calls are ignored.
func withCallback<Value: Sendable>(orWhenCancelled fallback: Value, _ start: (@escaping @Sendable (Value) -> Void) -> Void) async -> Value {
    let waiter = Waiter<Value>()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            waiter.wait(continuation)
            start { waiter.finish($0) }
        }
    } onCancel: {
        waiter.finish(fallback)
    }
}

extension ByteStream {
    func openNow() async -> (any Error)? {
        await withCallback(orWhenCancelled: CancellationError()) { done in open { done($0) } }
    }

    fileprivate func readNow(maximum: Int) async -> Data {
        await withCallback(orWhenCancelled: Data()) { done in read(minimum: 1, maximum: maximum) { data, _ in done(data) } }
    }

    fileprivate func writeNow(_ data: Data) async -> Bool {
        await withCallback(orWhenCancelled: false) { done in write(data) { done($0) } }
    }
}

/// A stream after its encryption handshake. Goes over any other stream.
///
/// The cipher and the stream under it must see the same order, so writes come from one queue, as
/// they do for every `ByteStream`. The same holds for reads: one at a time.
final class EncryptedStream: ByteStream {
    private struct Incoming {
        /// Still encrypted bytes. nil: all of them.
        var encrypted: Int?
        /// Decrypted, not asked for yet.
        var ready = Data()
    }

    private let inner: any ByteStream
    private let result: EncryptionHandshake.Result
    private let incoming: Mutex<Incoming>
    let isEncrypted: Bool

    init(_ inner: any ByteStream, _ result: EncryptionHandshake.Result) {
        self.inner = inner
        self.result = result
        isEncrypted = result.method == .rc4
        incoming = Mutex(Incoming(encrypted: isEncrypted ? nil : result.initialPayload))
        let rest = decrypt(result.rest)
        incoming.withLock { $0.ready = rest }
    }

    /// Runs the handshake over an open stream. nil when it fails or the task is cancelled; the
    /// stream is of no use then, and the caller closes it. `received` was read before.
    static func negotiate(_ handshake: EncryptionHandshake, over stream: any ByteStream, received: Data = Data()) async -> EncryptedStream? {
        var handshake = handshake
        var output = handshake.opening()
        do throws(EncryptionHandshake.Failure) {
            if !received.isEmpty { output += try handshake.receive(received) }
            while true {
                if !output.isEmpty { guard await stream.writeNow(output) else { return nil } }
                if let result = handshake.result { return Task.isCancelled ? nil : EncryptedStream(stream, result) }
                // The limits of the handshake decide how much of this can pile up.
                let data = await stream.readNow(maximum: 4_096)
                guard !data.isEmpty else { return nil }
                output = try handshake.receive(data)
            }
        } catch {
            return nil
        }
    }

    /// The torrent the peer named in the handshake.
    var infoHash: Digest20 { result.infoHash }
    var remote: PeerAddress { inner.remote }
    var transport: TorrentProgress.PeerRow.Transport { inner.transport }

    /// It is open already.
    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) { completion(nil) }

    private func decrypt(_ data: Data) -> Data {
        incoming.withLock { state in
            guard let encrypted = state.encrypted else { return result.incoming.apply(data) }
            guard encrypted > 0 else { return data }
            let head = Data(data.prefix(encrypted))
            state.encrypted = encrypted - head.count
            return result.incoming.apply(head) + data.dropFirst(head.count)
        }
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        let ready = incoming.withLock { state in
            let head = Data(state.ready.prefix(maximum))
            state.ready = Data(state.ready.dropFirst(head.count))
            return head
        }
        if !ready.isEmpty, ready.count >= minimum { return completion(ready, false) }
        inner.read(minimum: max(1, minimum - ready.count), maximum: maximum - ready.count) { [self] data, isAtEnd in
            completion(ready + decrypt(data), isAtEnd)
        }
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        inner.write(isEncrypted ? result.outgoing.apply(data) : data, completion)
    }

    func finishWriting() { inner.finishWriting() }
    func close() { inner.close() }
}

/// Makes outgoing connections that follow the encryption setting (spec/13 section 15.3).
struct PeerDialer: Sendable {
    /// TCP.
    let connector: any StreamConnecting
    let time: TimeSource
    let encryption: @Sendable () -> TorrentEncryption
    /// nil while uTP is not to be used.
    var utp: @Sendable () -> (any StreamConnecting)? = { nil }

    /// The stream sends `greeting`, our handshake, by itself before `open` calls back, because it is
    /// part of the encryption handshake. nil when the address may not be contacted.
    func stream(to address: PeerAddress, torrent: Digest20, greeting: Data, by way: DialingWay = .together) -> (any ByteStream)? {
        func dialed(_ connector: (any StreamConnecting)?) -> DialedStream? {
            guard let connector, let stream = connector.stream(to: address) else { return nil }
            return DialedStream(stream, connector: connector, torrent: torrent, greeting: greeting, encryption: encryption(), dialer: self)
        }
        let (utp, tcp) = (dialed(utp()), way == .onlyUTP ? nil : dialed(connector))
        guard let utp, let tcp else { return utp ?? tcp }
        return RacingStream(utp: utp, tcp: tcp, prefersUTP: way == .utpFirst, time: time)
    }
}

/// An outgoing connection: encrypted, plain, or first one and then the other.
final class DialedStream: ByteStream {
    static let openTimeout = Duration.seconds(10)
    static let handshakeTimeout = Duration.seconds(10)

    private struct State {
        var stream: any ByteStream
        var task: Task<Void, Never>?
        var isClosed = false
        var isConnecting = true
    }

    let remote: PeerAddress
    private let torrent: Digest20
    private let greeting: Data
    private let encryption: TorrentEncryption
    private let connector: any StreamConnecting
    private let dialer: PeerDialer
    /// Asked once the transport is connected, before anything is sent. False: give up.
    private let mayProceed = Mutex<@Sendable () async -> Bool>({ true })
    private let state: Mutex<State>

    init(_ stream: any ByteStream, connector: any StreamConnecting, torrent: Digest20, greeting: Data, encryption: TorrentEncryption, dialer: PeerDialer) {
        remote = stream.remote
        self.connector = connector
        self.torrent = torrent
        self.greeting = greeting
        self.encryption = encryption
        self.dialer = dialer
        state = Mutex(State(stream: stream))
    }

    private var stream: any ByteStream { state.withLock { $0.stream } }
    var transport: TorrentProgress.PeerRow.Transport { stream.transport }
    var isEncrypted: Bool { stream.isEncrypted }

    /// The transport has not connected yet.
    var isConnecting: Bool { state.withLock { $0.isConnecting } }
    func waitBeforeGreeting(_ gate: @escaping @Sendable () async -> Bool) { mayProceed.withLock { $0 = gate } }

    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        let task = Task {
            let error = await connect()
            if error != nil { stream.close() }
            completion(error)
        }
        let isClosed = state.withLock { state in
            state.task = task
            return state.isClosed
        }
        if isClosed { task.cancel() }
    }

    private func connect() async -> (any Error)? {
        // A peer that cannot be reached at all is not tried a second time.
        if let error = await opened(stream) { return error }
        state.withLock { $0.isConnecting = false }
        guard await mayProceed.withLock({ $0 })() else { return CancellationError() }
        if encryption != .off {
            if let encrypted = await encrypted(stream) { return replaceStream(with: encrypted) ? nil : CancellationError() }
            stream.close()
            guard encryption == .prefer, !Task.isCancelled, let plain = connector.stream(to: remote) else { return POSIXError(.ECONNABORTED) }
            guard replaceStream(with: plain) else { return CancellationError() }
            if let error = await opened(plain) { return error }
        }
        return await stream.writeNow(greeting) ? nil : POSIXError(.ECONNRESET)
    }

    private func opened(_ stream: any ByteStream) async -> (any Error)? {
        let outcome = Mutex<(any Error)?>(POSIXError(.ETIMEDOUT))
        await dialer.time.limit(Self.openTimeout) {
            let error = await stream.openNow()
            if !Task.isCancelled { outcome.withLock { $0 = error } }
        }
        return outcome.withLock { $0 }
    }

    private func encrypted(_ stream: any ByteStream) async -> EncryptedStream? {
        guard let randomness = EncryptionHandshake.Randomness() else { return nil }
        let handshake = EncryptionHandshake(connectingTo: torrent, greeting: greeting, allowsPlaintext: encryption == .prefer, randomness: randomness)
        let outcome = Mutex<EncryptedStream?>(nil)
        await dialer.time.limit(Self.handshakeTimeout) {
            let stream = await EncryptedStream.negotiate(handshake, over: stream)
            outcome.withLock { $0 = stream }
        }
        return outcome.withLock { $0 }
    }

    /// False when this stream was closed meanwhile; the new one is closed then.
    private func replaceStream(with new: any ByteStream) -> Bool {
        let isClosed = state.withLock { state in
            if !state.isClosed { state.stream = new }
            return state.isClosed
        }
        if isClosed { new.close() }
        return !isClosed
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        stream.read(minimum: minimum, maximum: maximum, completion)
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) { stream.write(data, completion) }
    func finishWriting() { stream.finishWriting() }

    func close() {
        let (stream, task) = state.withLock { state in
            state.isClosed = true
            return (state.stream, state.task)
        }
        task?.cancel()
        stream.close()
    }
}
