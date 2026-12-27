import Foundation
import MacDMModels
import Network
import Synchronization

/// What `Settings.torrentUseProxy` means for the proxy that is set (spec/13 section 20.16).
enum TorrentProxy: Sendable, Equatable {
    /// Not used for torrents.
    case none
    /// Trackers and peers go through it. Everything that cannot is turned off.
    case socks(ProxyServer)
    /// Only HTTP trackers go through it.
    case http(ProxyServer)
    /// Wanted, but none is set that could be used. Nothing is contacted then, rather than directly.
    case unusable

    init(_ settings: Settings, password: @Sendable () -> String?) {
        guard settings.torrentUseProxy else { self = .none; return }
        guard let parts = URLComponents(string: settings.proxy), var host = parts.host, !host.isEmpty else { self = .unusable; return }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let scheme = parts.scheme?.lowercased() ?? ""
        func server(_ usual: Int) -> ProxyServer? {
            guard let port = UInt16(exactly: parts.port ?? usual), port != 0 else { return nil }
            let user = parts.user.flatMap { $0.isEmpty ? nil : $0 }
            return ProxyServer(host: host, port: port, user: user, password: user == nil ? nil : password() ?? "")
        }
        switch scheme {
        case "socks5", "socks", "socks5h": self = server(1080).map(TorrentProxy.socks) ?? .unusable
        case "http": self = server(80).map(TorrentProxy.http) ?? .unusable
        case "https": self = server(443).map(TorrentProxy.http) ?? .unusable
        default: self = .unusable
        }
    }

    /// Peers are connected to without it.
    var allowsDirectPeers: Bool {
        switch self {
        case .none, .http: true
        case .socks, .unusable: false
        }
    }
}

struct ProxyServer: Sendable, Equatable, CustomStringConvertible {
    var host: String
    var port: UInt16
    var user: String?
    var password: String?

    /// Without the password, wherever it is printed.
    var description: String { "proxy" }
}

extension Settings {
    /// Turns everything off that cannot go through the proxy.
    func forTorrents(_ proxy: TorrentProxy) -> Settings {
        guard !proxy.allowsDirectPeers else { return self }
        var result = self
        result.torrentListenEnabled = false
        result.torrentPortForwarding = false
        result.torrentDHTEnabled = false
        result.torrentLSDEnabled = false
        result.torrentUTPEnabled = false
        return result
    }
}

/// The proxy as the settings are at any moment. Everything in the client that opens a connection asks
/// it at that time, so that none is made directly after the setting has changed.
final class ProxyGate: Sendable {
    private struct State {
        var key: Key?
        var proxy = TorrentProxy.none
    }
    private struct Key: Equatable {
        var isUsed: Bool
        var address: String
    }

    private let settings: @Sendable () -> Settings
    private let password: @Sendable () -> String?
    private let state = Mutex(State())

    init(settings: @escaping @Sendable () -> Settings, password: @escaping @Sendable () -> String?) {
        self.settings = settings
        self.password = password
    }

    var current: TorrentProxy { resolve(settings()) }

    /// The password is read from the keychain only when the settings have changed.
    private func resolve(_ settings: Settings) -> TorrentProxy {
        let key = Key(isUsed: settings.torrentUseProxy, address: settings.proxy)
        if let known = state.withLock({ $0.key == key ? $0.proxy : nil }) { return known }
        let proxy = TorrentProxy(settings, password: password)
        state.withLock { $0 = State(key: key, proxy: proxy) }
        return proxy
    }

    /// The owner may have entered another password.
    func refresh() { state.withLock { $0.key = nil } }

    var effectiveSettings: Settings {
        let settings = settings()
        return settings.forTorrents(resolve(settings))
    }
}

// MARK: - Peers

/// TCP to peers: directly, through the SOCKS5 proxy, or not at all.
struct ProxiedConnector: StreamConnecting {
    let direct: any StreamConnecting
    let policy: NetworkPolicy
    let queue: DispatchQueue
    let gate: ProxyGate

    func stream(to address: PeerAddress) -> (any ByteStream)? {
        switch gate.current {
        case .none, .http: return direct.stream(to: address)
        case .unusable: return nil
        case .socks(let proxy):
            guard policy.allowsPeer(address), policy.allowsHost(proxy.host), let port = NWEndpoint.Port(rawValue: proxy.port) else { return nil }
            policy.observe(.connection(host: proxy.host, port: proxy.port))
            let connection = NWConnection(host: NWEndpoint.Host(proxy.host), port: port, using: TCPStream.parameters(loopbackOnly: policy.loopbackOnly))
            return SOCKSStream(TCPStream(connection, remote: address, queue: queue), proxy)
        }
    }
}

/// SOCKS5 (RFC 1928) with a user name and password (RFC 1929), before the bytes of the connection.
final class SOCKSStream: ByteStream {
    enum Failure: Error, Equatable { case broken, refused, wrongLogin, unreachable(UInt8) }

    let remote: PeerAddress
    var transport: TorrentProgress.PeerRow.Transport { base.transport }
    private let base: any ByteStream
    private let proxy: ProxyServer

    init(_ base: any ByteStream, _ proxy: ProxyServer) {
        self.base = base
        self.proxy = proxy
        remote = base.remote
    }

    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        base.open { [self] error in
            if let error { return completion(error) }
            // Only one way to sign in is offered, so that a proxy that wants none cannot be mistaken
            // for one that has checked the password.
            exchange(Data(proxy.user == nil ? [5, 1, 0] : [5, 2, 0, 2]), 2, completion) { [self] answer in
                guard answer[0] == 5 else { return completion(Failure.broken) }
                switch answer[1] {
                case 0: connect(completion)
                case 2 where proxy.user != nil: signIn(completion)
                default: completion(Failure.refused)
                }
            }
        }
    }

    private func signIn(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        let user = Data((proxy.user ?? "").utf8), password = Data((proxy.password ?? "").utf8)
        guard (1...255).contains(user.count), password.count <= 255 else { return completion(Failure.wrongLogin) }
        // A password of no length is not allowed by the standard, and yet what most programs send.
        let request = Data([1, UInt8(user.count)]) + user + Data([UInt8(password.count)]) + password
        exchange(request, 2, completion) { [self] answer in
            guard answer[1] == 0 else { return completion(Failure.wrongLogin) }
            connect(completion)
        }
    }

    private func connect(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        let port = Data([UInt8(remote.port >> 8), UInt8(remote.port & 0xFF)])
        exchange(Data([5, 1, 0, remote.isIPv6 ? 4 : 1]) + remote.ip + port, 5, completion) { [self] answer in
            guard answer[0] == 5 else { return completion(Failure.broken) }
            guard answer[1] == 0 else { return completion(Failure.unreachable(answer[1])) }
            // The rest is the proxy's own address, of which nobody needs to know.
            let rest: Int
            switch answer[3] {
            case 1: rest = 3 + 2
            case 4: rest = 15 + 2
            case 3: rest = Int(answer[4]) + 2
            default: return completion(Failure.broken)
            }
            base.read(minimum: rest, maximum: rest) { data, _ in completion(data.count == rest ? nil : Failure.broken) }
        }
    }

    /// Sends, and reads exactly `count` bytes.
    private func exchange(_ request: Data, _ count: Int, _ completion: @escaping @Sendable ((any Error)?) -> Void,
                          _ next: @escaping @Sendable ([UInt8]) -> Void) {
        base.write(request) { [base] isOpen in
            guard isOpen else { return completion(Failure.broken) }
            base.read(minimum: count, maximum: count) { data, _ in
                guard data.count == count else { return completion(Failure.broken) }
                next([UInt8](data))
            }
        }
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) { base.read(minimum: minimum, maximum: maximum, completion) }
    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) { base.write(data, completion) }
    func finishWriting() { base.finishWriting() }
    func close() { base.close() }
}

// MARK: - Trackers

/// Announces as the proxy setting says. The session under it is made anew when that changes, and what
/// it was doing is cancelled.
final class ProxiedTracker: TrackerAnnouncing {
    private let make: @Sendable (TorrentProxy) -> any TrackerAnnouncing
    private let gate: ProxyGate
    private let state: Mutex<(proxy: TorrentProxy, client: any TrackerAnnouncing)?>

    init(gate: ProxyGate, make: @escaping @Sendable (TorrentProxy) -> any TrackerAnnouncing) {
        self.gate = gate
        self.make = make
        state = Mutex(nil)
    }

    private func client(for address: String) throws(TrackerError) -> any TrackerAnnouncing {
        let proxy = gate.current
        let isUDP = address.lowercased().hasPrefix("udp:")
        switch proxy {
        case .unusable: throw TrackerError("No proxy is set that torrents could use.")
        case .socks where isUDP: throw TrackerError("UDP trackers are not used with a proxy.")
        case .socks where TorrentProxy.isThisMac(URLComponents(string: address)?.host): throw TrackerError("A tracker on this Mac cannot be reached through the proxy.")
        default: break
        }
        return state.withLock { state in
            if let state, state.proxy == proxy { return state.client }
            state?.client.cancel()
            let client = make(proxy)
            state = (proxy, client)
            return client
        }
    }

    /// Ends requests that go another way than they should now.
    func proxyChanged() {
        let proxy = gate.current
        state.withLock { state in
            guard let old = state, old.proxy != proxy else { return }
            old.client.cancel()
            state = nil
        }
    }

    func announce(_ request: AnnounceRequest, to address: String) async throws -> AnnounceResponse {
        try await client(for: address).announce(request, to: address)
    }

    func scrape(_ hashes: [Digest20], at address: String) async throws -> ScrapeResponse {
        try await client(for: address).scrape(hashes, at: address)
    }
}

extension TorrentProxy {
    /// For the session of HTTP trackers. The names of trackers are looked up by the proxy. There are no
    /// exceptions, whatever `Settings.proxyBypass` says: they would tell the tracker who is asking.
    func configure(_ configuration: URLSessionConfiguration) {
        switch self {
        case .none, .unusable: break
        case .socks(let server):
            guard let port = NWEndpoint.Port(rawValue: server.port) else { return }
            var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(server.host), port: port))
            proxy.allowFailover = false
            if let user = server.user { proxy.applyCredential(username: user, password: server.password ?? "") }
            configuration.proxyConfigurations = [proxy]
        case .http(let server):
            // Not as a `ProxyConfiguration`: that one opens a tunnel for http as well, which many
            // proxies allow for https only.
            var dictionary: [AnyHashable: Any] = [:]
            for kind in ["HTTP", "HTTPS"] {
                dictionary["\(kind)Enable"] = 1
                dictionary["\(kind)Proxy"] = server.host
                dictionary["\(kind)Port"] = Int(server.port)
            }
            configuration.connectionProxyDictionary = dictionary
        }
    }

    /// macOS never uses a SOCKS proxy for these.
    static func isThisMac(_ host: String?) -> Bool {
        guard let host = host?.lowercased().trimmingCharacters(in: ["[", "]", "."]) else { return true }
        return host == "localhost" || host.hasSuffix(".localhost") || PeerAddress(host: host, port: 1)?.isLoopback == true
    }

    /// Signs in to an HTTP proxy for a plain http address, where macOS does not ask for a password.
    /// This Mac itself is always reached without the proxy, so it must not see the header.
    func signed(_ request: URLRequest) -> URLRequest {
        guard case .http(let server) = self, let user = server.user, request.url?.scheme?.lowercased() == "http", !Self.isThisMac(request.url?.host())
        else { return request }
        var request = request
        request.setValue("Basic " + Data("\(user):\(server.password ?? "")".utf8).base64EncodedString(), forHTTPHeaderField: "Proxy-Authorization")
        return request
    }
}
