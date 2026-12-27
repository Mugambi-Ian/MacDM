import Foundation
import Network
import Synchronization

/// A SOCKS5 and HTTP proxy on this Mac. It connects only to this Mac: names are looked up in `names`,
/// and everything else is refused and written down.
public final class TestProxy: Sendable {
    public enum Kind: Sendable { case socks5, http }

    public struct Request: Sendable, Equatable {
        /// As the client sent it.
        public var host: String
        public var port: UInt16
        public var isName: Bool

        public init(host: String, port: UInt16, isName: Bool) {
            self.host = host
            self.port = port
            self.isName = isName
        }
    }

    fileprivate struct State {
        var requests: [Request] = []
        var refusals = 0
        var outgoing: Set<UInt16> = []
        var connections: [NWConnection] = []
    }

    public let port: UInt16
    private let listener: NWListener
    private let relay: Relay

    fileprivate final class Relay: Sendable {
        let kind: Kind
        let login: (user: String, password: String)?
        let names: [String: UInt16?]
        let state = Mutex(State())
        let queue = DispatchQueue(label: "test.proxy", attributes: .concurrent)

        init(_ kind: Kind, _ login: (String, String)?, _ names: [String: UInt16?]) {
            self.kind = kind
            self.login = login
            self.names = names
        }
    }

    /// `names`: hosts that stand for this Mac. A port with one takes the place of the one asked for.
    public init(_ kind: Kind, login: (user: String, password: String)? = nil, names: [String: UInt16?] = [:]) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let relay = Relay(kind, login, names)
        listener.newConnectionHandler = { connection in
            relay.state.withLock { $0.connections.append(connection) }
            connection.start(queue: relay.queue)
            Task { await relay.serve(connection) }
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: relay.queue)
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        guard let port = listener.port?.rawValue else { throw POSIXError(.EADDRNOTAVAIL) }
        self.port = port
        self.listener = listener
        self.relay = relay
    }

    deinit { stop() }

    public func stop() {
        listener.cancel()
        for connection in relay.state.withLock({ $0.connections }) { connection.cancel() }
    }

    public var requests: [Request] { relay.state.withLock { $0.requests } }
    /// Wrong or missing passwords, and hosts that are not on this Mac.
    public var refusals: Int { relay.state.withLock { $0.refusals } }
    /// The ports its own connections come from.
    public var outgoingPorts: Set<UInt16> { relay.state.withLock { $0.outgoing } }
}

/// Callers that went away before they had said what they wanted. Such a one was not refused: a
/// client that gives up a connection it no longer needs is no mistake of the proxy's or its own.
private let departed = Mutex<Set<ObjectIdentifier>>([])

private extension NWConnection {
    func read(_ minimum: Int, _ maximum: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: minimum, maximumLength: maximum) { [weak self] data, _, isComplete, error in
                if let self, error != nil || (isComplete && (data?.count ?? 0) < minimum) {
                    departed.withLock { _ = $0.insert(ObjectIdentifier(self)) }
                }
                continuation.resume(returning: data)
            }
        }
    }

    func bytes(_ count: Int) async -> [UInt8]? {
        guard count > 0 else { return [] }
        guard let data = await read(count, count), data.count == count else { return nil }
        return [UInt8](data)
    }

    @discardableResult
    func write(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) }) }
    }
}

private extension TestProxy.Relay {
    func serve(_ client: NWConnection) async {
        let isServed = kind == .socks5 ? await socks(client) : await http(client)
        let hasLeft = departed.withLock { $0.remove(ObjectIdentifier(client)) != nil }
        if !isServed {
            if !hasLeft { state.withLock { $0.refusals += 1 } }
            client.cancel()
        }
    }

    func socks(_ client: NWConnection) async -> Bool {
        guard let start = await client.bytes(2), start[0] == 5, let methods = await client.bytes(Int(start[1])) else { return false }
        if let login {
            guard methods.contains(2) else {
                await client.write(Data([5, 0xFF]))
                return false
            }
            await client.write(Data([5, 2]))
            guard let head = await client.bytes(2), let user = await client.bytes(Int(head[1])), let length = await client.bytes(1),
                  let password = await client.bytes(Int(length[0])) else { return false }
            let isRight = user == Array(login.user.utf8) && password == Array(login.password.utf8)
            await client.write(Data([1, isRight ? 0 : 1]))
            guard isRight else { return false }
        } else {
            await client.write(Data([5, 0]))
        }
        guard let request = await client.bytes(4), request[0] == 5, request[1] == 1 else { return false }
        let host: String
        switch request[3] {
        case 1:
            guard let ip = await client.bytes(4) else { return false }
            host = ip.map(String.init).joined(separator: ".")
        case 4:
            guard let ip = await client.bytes(16), let address = IPv6Address(Data(ip)) else { return false }
            host = "\(address)"
        case 3:
            guard let length = await client.bytes(1), let name = await client.bytes(Int(length[0])) else { return false }
            host = String(decoding: name, as: UTF8.self)
        default: return false
        }
        guard let ends = await client.bytes(2) else { return false }
        guard let server = await connect(host, UInt16(ends[0]) << 8 | UInt16(ends[1]), isName: request[3] == 3) else {
            await client.write(Data([5, 5, 0, 1, 0, 0, 0, 0, 0, 0]))
            return false
        }
        // Answers with a name, the rarest of the three.
        await client.write(Data([5, 0, 0, 3, 5]) + Data("proxy".utf8) + Data([0, 0]))
        join(client, server)
        return true
    }

    func http(_ client: NWConnection) async -> Bool {
        var head = Data()
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            guard head.count < 65_536, let more = await client.read(1, 65_536), !more.isEmpty else { return false }
            head.append(more)
        }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        if let login {
            let wanted = "Basic " + Data("\(login.user):\(login.password)".utf8).base64EncodedString()
            let given = lines.first { $0.lowercased().hasPrefix("proxy-authorization:") }?.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces)
            guard given == wanted else {
                await client.write(Data("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"p\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return false
            }
        }
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3 else { return false }
        if parts[0] == "CONNECT" {
            guard let target = URLComponents(string: "http://\(parts[1])"), let host = target.host, let port = target.port.flatMap({ UInt16(exactly: $0) }),
                  let server = await connect(host, port, isName: IPv4Address(host) == nil) else { return false }
            await client.write(Data("HTTP/1.1 200 OK\r\n\r\n".utf8))
            join(client, server)
            return true
        }
        guard let target = URLComponents(string: String(parts[1])), let host = target.host,
              let server = await connect(host, target.port.flatMap { UInt16(exactly: $0) } ?? 80, isName: IPv4Address(host) == nil) else { return false }
        let path = target.percentEncodedPath + (target.percentEncodedQuery.map { "?" + $0 } ?? "")
        var kept = lines.dropFirst().filter { !$0.lowercased().hasPrefix("proxy-") && !$0.lowercased().hasPrefix("connection:") }
        kept.insert("Connection: close", at: kept.startIndex)
        await server.write(Data("\(parts[0]) \(path) HTTP/1.1\r\n\(kept.joined(separator: "\r\n"))".utf8))
        join(client, server)
        return true
    }

    func connect(_ host: String, _ port: UInt16, isName: Bool) async -> NWConnection? {
        state.withLock { $0.requests.append(.init(host: host, port: port, isName: isName)) }
        var target = (host: host, port: port)
        if let known = names[host] { target = ("127.0.0.1", known ?? port) }
        guard target.host.hasPrefix("127.") || target.host == "::1", let end = NWEndpoint.Port(rawValue: target.port) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let server = NWConnection(host: NWEndpoint.Host(target.host), port: end, using: parameters)
        let (states, continuation) = AsyncStream<NWConnection.State>.makeStream()
        server.stateUpdateHandler = { continuation.yield($0) }
        server.start(queue: queue)
        for await connection in states {
            switch connection {
            case .ready:
                server.stateUpdateHandler = nil
                state.withLock { state in
                    state.connections.append(server)
                    if case .hostPort(_, let port)? = server.currentPath?.localEndpoint { state.outgoing.insert(port.rawValue) }
                }
                return server
            case .waiting, .failed, .cancelled:
                server.cancel()
                return nil
            default: continue
            }
        }
        return nil
    }

    func join(_ a: NWConnection, _ b: NWConnection) {
        pump(a, b)
        pump(b, a)
    }

    func pump(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            guard error == nil else {
                to.cancel()
                return from.cancel()
            }
            to.send(content: data, contentContext: isComplete ? .finalMessage : .defaultMessage, isComplete: isComplete, completion: .contentProcessed { [self] failure in
                guard failure == nil else { return from.cancel() }
                if !isComplete { pump(from, to) }
            })
        }
    }
}
