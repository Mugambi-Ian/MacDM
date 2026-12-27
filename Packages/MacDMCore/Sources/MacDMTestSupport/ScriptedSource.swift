import Foundation
import Network
import Synchronization

/// A search source on 127.0.0.1 that answers as a test tells it to and records what it was asked.
public final class ScriptedSource: Sendable {
    public struct Request: Sendable, Equatable {
        public var path: String
        /// Decoded.
        public var query: [String: String]
        /// The request line's address exactly as sent.
        public var target: String
        /// Lowercased names.
        public var headers: [String: String]
    }

    public struct Reply: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data
        /// Read the request and never answer.
        public var hangs: Bool

        public init(status: Int = 200, headers: [String: String] = [:], body: Data = Data(), hangs: Bool = false) {
            self.status = status
            self.headers = headers
            self.body = body
            self.hangs = hangs
        }

        public static func text(_ body: String, status: Int = 200) -> Reply { Reply(status: status, body: Data(body.utf8)) }
        public static func redirect(to location: String, status: Int = 302) -> Reply {
            Reply(status: status, headers: ["Location": location])
        }
        public static let hang = Reply(hangs: true)
    }

    private struct State {
        var requests: [Request] = []
        var connections: [NWConnection] = []
    }

    private let state = Mutex(State())
    private let listener: NWListener
    private let handler: @Sendable (Request) -> Reply
    private let queue = DispatchQueue(label: "scripted-source")

    public var requests: [Request] { state.withLock { $0.requests } }
    public var port: Int { Int(listener.port?.rawValue ?? 0) }
    public var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/api")! }

    public static func start(_ handler: @escaping @Sendable (Request) -> Reply) async throws -> ScriptedSource {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let source = ScriptedSource(listener: try NWListener(using: parameters), handler: handler)
        try await source.listen()
        return source
    }

    private init(listener: NWListener, handler: @escaping @Sendable (Request) -> Reply) {
        self.listener = listener
        self.handler = handler
    }

    deinit { stop() }

    public func stop() {
        listener.cancel()
        for connection in state.withLock({ $0.connections }) { connection.cancel() }
    }

    private func listen() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            state.withLock { $0.connections.append(connection) }
            connection.start(queue: queue)
            read(connection, Data())
        }
        let waiting = Mutex<CheckedContinuation<Void, any Error>?>(nil)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            waiting.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let result: Result<Void, any Error>? = switch state {
                case .ready: .success(())
                case .failed(let error): .failure(error)
                case .cancelled: .failure(CancellationError())
                default: nil
                }
                guard let result else { return }
                waiting.withLock { pending in
                    pending?.resume(with: result)
                    pending = nil
                }
            }
            listener.start(queue: queue)
        }
    }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var received = received
            received.append(data ?? Data())
            if let end = received.firstRange(of: Data("\r\n\r\n".utf8)) {
                answer(connection, String(decoding: received[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil || received.count > 256 * 1024 {
                connection.cancel()
            } else {
                read(connection, received)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2, let parts = URLComponents(string: String(first[1])) else { return connection.cancel() }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(
            path: parts.path,
            query: Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first }),
            target: String(first[1]), headers: headers)
        state.withLock { $0.requests.append(request) }
        let reply = handler(request)
        guard !reply.hangs else { return }
        var fields = reply.headers
        fields["Content-Length"] = fields["Content-Length"] ?? String(reply.body.count)
        fields["Connection"] = "close"
        var response = "HTTP/1.1 \(reply.status) Status\r\n"
        for (name, value) in fields { response += "\(name): \(value)\r\n" }
        response += "\r\n"
        connection.send(content: Data(response.utf8) + reply.body, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}
