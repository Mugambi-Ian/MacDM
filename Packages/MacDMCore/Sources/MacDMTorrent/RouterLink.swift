import Foundation
import Network
import Synchronization

/// Why a port is not forwarded. The text is shown to the owner.
struct ForwardingError: Error, Equatable {
    var message: String
    /// The owner has not given MacDM access to the local network.
    var isDenied = false

    init(_ message: String) { self.message = message }
    static let denied: ForwardingError = {
        var error = ForwardingError("MacDM is not allowed to use the local network.")
        error.isDenied = true
        return error
    }()
}

/// A conversation with one device on the local network. Closed when its task is cancelled.
final class RouterLink: Sendable {
    private static let queue = DispatchQueue(label: "local.macdm.torrent.forwarding")
    private let connection: NWConnection
    private let denied = Atomic(false)

    /// nil when the address may not be contacted.
    init?(to ip: Data, port: UInt16, over parameters: NWParameters, in network: ForwardingNetwork) {
        guard network.maySend(to: ip), let endpoint = PeerAddress(ip: ip, port: port)?.endpoint else { return nil }
        parameters.preferNoProxies = true
        if network.isLoopbackOnly { parameters.requiredInterfaceType = .loopback }
        connection = NWConnection(to: endpoint, using: parameters)
        connection.stateUpdateHandler = { [connection, weak self] state in
            switch state {
            case .waiting:
                if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { self?.denied.store(true, ordering: .relaxed) }
                connection.cancel()
            case .failed: connection.cancel()
            case .cancelled: connection.stateUpdateHandler = nil
            default: break
            }
        }
        connection.start(queue: Self.queue)
    }

    deinit { connection.cancel() }

    var isDenied: Bool { denied.load(ordering: .relaxed) }
    func close() { connection.cancel() }
    func send(_ data: Data) { connection.send(content: data, completion: .idempotent) }

    /// One packet; nil when nothing more can come.
    func receivePacket() async -> Data? {
        await withCallback(orWhenCancelled: nil) { [connection] done in connection.receiveMessage { data, _, _, error in done(error == nil ? data ?? Data() : nil) } }
    }

    /// Some bytes of a stream; empty at the end.
    func receiveBytes() async -> (data: Data, isAtEnd: Bool) {
        await withCallback(orWhenCancelled: (Data(), true)) { [connection] done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in done((data ?? Data(), isComplete || error != nil)) }
        }
    }
}

/// Runs `operation` for at most `limit`; nil when it took longer. It must end when cancelled.
func within<Value: Sendable>(_ limit: Duration, _ time: TimeSource, _ operation: @escaping @Sendable () async -> Value?) async -> Value? {
    await withTaskGroup(of: Value?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await time.sleep(limit)
            return nil
        }
        defer { group.cancelAll() }
        return await group.next() ?? nil
    }
}

extension ForwardingNetwork {
    /// Sends `packet` to the router until something that `read` accepts comes back, or `limit` is
    /// over, or the system says that nobody listens there.
    func ask<Answer: Sendable>(_ router: Router, _ packet: Data, limit: Duration, _ time: TimeSource,
                               read: @escaping @Sendable (Data) -> Answer?) async throws(ForwardingError) -> Answer? {
        guard let link = RouterLink(to: router.address, port: mappingPort, over: .udp, in: self) else { return nil }
        defer { link.close() }
        let answer = await within(limit, time) {
            await withTaskGroup(of: Answer?.self) { group in
                group.addTask {
                    while let packet = await link.receivePacket() {
                        if let answer = read(packet) { return answer }
                    }
                    return nil
                }
                // Both protocols: again after 250 ms, and then after twice as long each time.
                group.addTask {
                    var pause = Duration.milliseconds(250)
                    repeat {
                        link.send(packet)
                        guard (try? await time.sleep(pause)) != nil else { break }
                        pause *= 2
                    } while !Task.isCancelled
                    return nil
                }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
        }
        if answer == nil, link.isDenied { throw .denied }
        return answer
    }

    /// One HTTP request without redirects, proxies, or cookies. Written by hand because App
    /// Transport Security stands in the way of `URLSession` here, and to stay with one address.
    func request(_ method: String, _ url: DeviceURL, headers: [(String, String)] = [], body: Data = Data(), _ time: TimeSource)
        async throws(ForwardingError) -> HTTPReply? {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 5
        guard let link = RouterLink(to: url.address, port: url.port, over: NWParameters(tls: nil, tcp: tcp), in: self) else { return nil }
        defer { link.close() }
        var head = "\(method) \(url.path) HTTP/1.1\r\nHost: \(url.host)\r\nUser-Agent: macOS UPnP/1.1 MacDM/1.0\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if method == "POST" { head += "Content-Length: \(body.count)\r\n" }
        link.send(Data((head + "\r\n").utf8) + body)
        let reply = await within(.seconds(5), time) { () -> HTTPReply? in
            var received = Data()
            while true {
                let (data, isAtEnd) = await link.receiveBytes()
                received += data
                guard received.count <= HTTPReply.limit else { return nil }
                switch HTTPReply.parse(received, isAtEnd: isAtEnd) {
                case .complete(let reply): return reply
                case .invalid: return nil
                case .incomplete: if isAtEnd { return nil }
                }
            }
        }
        if reply == nil, link.isDenied { throw .denied }
        return reply
    }
}

struct HTTPReply: Sendable, Equatable {
    enum Parsed: Equatable { case complete(HTTPReply), incomplete, invalid }

    /// Of everything received, headers and framing included (spec/13 section 16.4).
    static let limit = 256 * 1024
    private static let headLimit = 16 * 1024

    var status: Int
    var body: Data

    static func parse(_ data: Data, isAtEnd: Bool) -> Parsed {
        var data = data
        // Only the answer after "100 Continue" counts. More than a few of those are no answer.
        for _ in 0..<8 {
            guard let result = parseOne(&data, isAtEnd: isAtEnd) else { continue }
            return result
        }
        return .invalid
    }

    /// nil: that was an interim answer, and `data` is now what follows it.
    private static func parseOne(_ data: inout Data, isAtEnd: Bool) -> Parsed? {
        guard let end = data.prefix(headLimit + 4).firstRange(of: Data("\r\n\r\n".utf8)) else { return data.count > headLimit ? .invalid : .incomplete }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), parts[1].utf8.count == 3, let status = Int(parts[1]), status >= 100 else { return .invalid }
        let rest = Data(data[end.upperBound...])
        if status < 200 {
            data = rest
            return nil
        }

        func value(_ name: String) -> String? {
            lines.dropFirst().lazy.compactMap { line in
                guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name else { return nil }
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }.first
        }
        if value("transfer-encoding")?.lowercased().contains("chunked") == true { return chunked(rest, status) }
        if let text = value("content-length") {
            guard let length = Int(text), (0...limit).contains(length) else { return .invalid }
            return rest.count >= length ? .complete(HTTPReply(status: status, body: Data(rest.prefix(length)))) : .incomplete
        }
        return isAtEnd ? .complete(HTTPReply(status: status, body: rest)) : .incomplete
    }

    private static func chunked(_ data: Data, _ status: Int) -> Parsed {
        var body = Data()
        var position = data.startIndex
        while true {
            guard let end = data[position...].prefix(64).firstRange(of: Data("\r\n".utf8)) else { return data.endIndex - position >= 64 ? .invalid : .incomplete }
            let digits = String(decoding: data[position..<end.lowerBound].prefix { $0 != UInt8(ascii: ";") }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard let length = Int(digits, radix: 16), (0...limit).contains(length) else { return .invalid }
            // Whatever follows the last chunk is of no interest.
            if length == 0 { return .complete(HTTPReply(status: status, body: body)) }
            guard data.endIndex - end.upperBound >= length + 2 else { return .incomplete }
            body += data[end.upperBound..<(end.upperBound + length)]
            position = end.upperBound + length + 2
        }
    }
}

/// An `http` address on a device that has been found.
struct DeviceURL: Sendable, Equatable {
    let address: Data
    let port: UInt16
    /// With the query.
    let path: String

    var host: String { address.map(String.init).joined(separator: ".") + (port == 80 ? "" : ":\(port)") }
    fileprivate var text: String { "http://\(host)\(path)" }

    /// nil unless it is plain HTTP to exactly this device, written as an address (spec/13 section 16.4).
    init?(_ text: String, on device: Data) {
        guard text.utf8.count <= 2_048, let parts = URLComponents(string: text), parts.scheme?.lowercased() == "http",
              parts.user == nil, parts.password == nil, parts.host == device.map(String.init).joined(separator: "."), device.count == 4,
              let port = UInt16(exactly: parts.port ?? 80), port != 0
        else { return nil }
        address = device
        self.port = port
        let path = (parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath) + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        guard path.hasPrefix("/"), path.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        self.path = path
    }

    /// A link in a document from here, relative or not. Under the same rule.
    func resolve(_ link: String, base: String?) -> DeviceURL? {
        let start = base.flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? URL(string: text)
        guard link.utf8.count <= 2_048, let start, let url = URL(string: link, relativeTo: start) else { return nil }
        return DeviceURL(url.absoluteString, on: address)
    }
}
