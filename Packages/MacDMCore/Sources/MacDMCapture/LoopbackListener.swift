import Foundation
import Network
import Synchronization

/// A pair of listeners on one port, `127.0.0.1` and `::1`, and nothing else.
final class LoopbackListener: Sendable {
    let port: Int
    private let listeners: [NWListener]

    private init(port: Int, listeners: [NWListener]) {
        self.port = port
        self.listeners = listeners
    }

    deinit { for listener in listeners { listener.cancel() } }

    /// Port 0 picks a free one. `onFailure` is called if a listener stops working later.
    static func open(
        port: Int, onConnection: @escaping @Sendable (NWConnection, _ port: Int) -> Void,
        onFailure: @escaping @Sendable (_ port: Int) -> Void
    ) async throws(CaptureServerError) -> LoopbackListener {
        guard let requested = UInt16(exactly: port) else { throw .listenerFailed("The port must be 0 to 65535.") }
        // The free port found for IPv4 may be taken on IPv6; then look for another.
        var attempts = requested == 0 ? 20 : 1
        while true {
            attempts -= 1
            let first: (listener: NWListener, port: UInt16)
            do {
                first = try await listen(on: .ipv4(.loopback), port: requested, onConnection, onFailure)
            } catch {
                throw error.publicError(port: port)
            }
            do {
                let second = try await listen(on: .ipv6(.loopback), port: first.port, onConnection, onFailure)
                return LoopbackListener(port: Int(first.port), listeners: [first.listener, second.listener])
            } catch .portInUse where attempts > 0 {
                await close(first.listener)
            } catch .addressUnavailable {
                // This Mac has IPv6 turned off, so nobody can reach `::1` either.
                return LoopbackListener(port: Int(first.port), listeners: [first.listener])
            } catch {
                await close(first.listener)
                throw error.publicError(port: Int(first.port))
            }
        }
    }

    /// Returns once the port is free again.
    func close() async {
        for listener in listeners { await Self.close(listener) }
    }

    // MARK: -

    private enum Failure: Error {
        case portInUse, addressUnavailable, other(String)

        init(_ error: NWError) {
            self = switch error {
            case .posix(.EADDRINUSE): .portInUse
            case .posix(.EADDRNOTAVAIL): .addressUnavailable
            default: .other(error.localizedDescription)
            }
        }

        func publicError(port: Int) -> CaptureServerError {
            switch self {
            case .portInUse: .portInUse(port)
            case .addressUnavailable: .listenerFailed("The loopback address is not available.")
            case .other(let text): .listenerFailed(text)
            }
        }
    }

    private static let queue = DispatchQueue(label: "local.macdm.capture")

    private static func listen(
        on host: NWEndpoint.Host, port: UInt16,
        _ onConnection: @escaping @Sendable (NWConnection, Int) -> Void, _ onFailure: @escaping @Sendable (Int) -> Void
    ) async throws(Failure) -> (listener: NWListener, port: UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.requiredInterfaceType = .loopback
        // Needed for the two addresses to share a port, and to reopen a port that was just closed.
        // A second listener on the same address is still refused.
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw (error as? NWError).map(Failure.init) ?? .other(error.localizedDescription)
        }

        let result: Result<UInt16, Failure> = await withCheckedContinuation { continuation in
            let waiting = Mutex<CheckedContinuation<Result<UInt16, Failure>, Never>?>(continuation)
            let answer: @Sendable (Result<UInt16, Failure>) -> Bool = { result in
                guard let continuation = waiting.withLock({ $0.take() }) else { return false }
                continuation.resume(returning: result)
                return true
            }
            listener.newConnectionHandler = { [weak listener] connection in
                guard let port = listener?.port?.rawValue else { return connection.cancel() }
                onConnection(connection, Int(port))
            }
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready: _ = answer(.success(listener?.port?.rawValue ?? 0))
                case .waiting(let error), .failed(let error):
                    if !answer(.failure(Failure(error))) { onFailure(Int(listener?.port?.rawValue ?? 0)) }
                case .cancelled: _ = answer(.failure(.other("The listener was cancelled.")))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        switch result {
        case .success(let port): return (listener, port)
        case .failure(let failure):
            listener.cancel()
            throw failure
        }
    }

    private static func close(_ listener: NWListener) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiting = Mutex<CheckedContinuation<Void, Never>?>(continuation)
            queue.async {
                if case .cancelled = listener.state { waiting.withLock { $0.take() }?.resume(); return }
                listener.stateUpdateHandler = { state in
                    if case .cancelled = state { waiting.withLock { $0.take() }?.resume() }
                }
                listener.cancel()
            }
        }
    }
}

extension NWConnection {
    /// The next bytes, or nil once the peer has finished or the connection is gone.
    func read() async -> Data? {
        await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in
                continuation.resume(returning: data?.isEmpty == false ? data : nil)
            }
        }
    }

    /// Sends the last bytes and closes this side.
    func finish(with data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            send(content: data, contentContext: .finalMessage, isComplete: true,
                 completion: .contentProcessed { _ in continuation.resume() })
        }
    }
}
