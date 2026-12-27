import Foundation

enum AnnounceEvent: UInt32, Sendable, Equatable {
    // Raw values from BEP 15.
    case none = 0, completed = 1, started = 2, stopped = 3

    var httpValue: String? {
        switch self {
        case .none: nil
        case .completed: "completed"
        case .started: "started"
        case .stopped: "stopped"
        }
    }
}

struct AnnounceRequest: Sendable, Equatable {
    var infoHash: Digest20
    var peerID: PeerID
    /// Where peers can reach us.
    var port: UInt16
    var uploaded: Int64
    var downloaded: Int64
    var left: Int64
    var event: AnnounceEvent
    /// Lets the tracker recognise us after our address changes.
    var key: UInt32
    var wanted = 80
    /// Told to HTTP trackers that are asked over IPv4, so that they also know the other one (BEP 7).
    var ipv6: PeerAddress?
}

struct AnnounceResponse: Sendable, Equatable {
    static let maximumPeers = 1_000
    /// Seconds.
    var interval: Int64
    var minimumInterval: Int64?
    var peers: [PeerAddress]
    var seeds: Int?
    var leechers: Int?
}

/// Never contains the tracker's address, which can carry a passkey.
struct TrackerError: Error, Equatable {
    static let maximumLength = 200
    var message: String
    /// The tracker's own words, which can repeat a passkey. `hiding` comes before anybody sees them.
    private(set) var isQuoted = false
    init(_ message: String) { self.message = message }

    /// What a tracker says about a failure is shown to the owner, so it is cut and cleaned.
    init(fromTracker text: String) {
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.lazy.filter { ![.control, .format].contains($0.properties.generalCategory) }.prefix(4_096)))
        message = clean.isEmpty ? "The tracker refused the request." : clean
        isQuoted = !clean.isEmpty
    }

    /// Without what only the owner should know: every part of `address` after the host, in any spelling.
    func hiding(_ address: String) -> TrackerError {
        guard isQuoted else { return self }
        var parts: Set<String> = []
        if let address = URLComponents(string: address) {
            parts = [address.user, address.password].compactMap { $0 }.reduce(into: parts) { $0.insert($1) }
            parts.formUnion(address.percentEncodedPath.split(separator: "/").map(String.init))
            for item in address.percentEncodedQueryItems ?? [] { parts.insert(item.value ?? item.name) }
        }
        for part in parts {
            let plain = part.removingPercentEncoding ?? part
            parts.insert(plain)
            if let encoded = plain.addingPercentEncoding(withAllowedCharacters: .alphanumerics) { parts.insert(encoded) }
        }
        // Words that every tracker's address has, and numbers and the like, which are no secrets.
        let harmless: Set = ["announce", "announce.php", "scrape", "scrape.php", "tracker"]
        var text = message
        for part in parts.sorted(by: { $0.count > $1.count }) where part.count >= 4 && !harmless.contains(part.lowercased()) {
            text = text.replacingOccurrences(of: part, with: "\u{2026}", options: .caseInsensitive)
        }
        // An address in it can be another one of this tracker's, with secrets that are not known here.
        guard !text.contains("://") else { return TrackerError("The tracker refused the request.") }
        return TrackerError(String(text.prefix(Self.maximumLength)))
    }
}

protocol TrackerAnnouncing: Sendable {
    /// Throws a `TrackerError` or `CancellationError`.
    func announce(_ request: AnnounceRequest, to address: String) async throws -> AnnounceResponse
    /// `address` is where it takes announces. Throws the same.
    func scrape(_ hashes: [Digest20], at address: String) async throws -> ScrapeResponse
    /// Ends what is going on; the client is not used again.
    func cancel()
}

extension TrackerAnnouncing {
    func scrape(_ hashes: [Digest20], at address: String) async throws -> ScrapeResponse { throw TrackerError("The tracker tells no numbers.") }
    func cancel() {}
}

/// Picks HTTP or UDP by scheme, and asks the network policy first.
struct TrackerClient: TrackerAnnouncing {
    let http: HTTPTracker
    let udp: UDPTracker
    let policy: NetworkPolicy

    init(session configuration: @Sendable (URLSessionConfiguration) -> Void, policy: NetworkPolicy, time: TimeSource, userAgent: String,
         proxy: TorrentProxy = .none) {
        http = HTTPTracker(configure: configuration, policy: policy, userAgent: userAgent, proxy: proxy)
        udp = UDPTracker(time: time, policy: policy)
        self.policy = policy
    }

    func cancel() { http.cancel() }

    private enum Target { case http, udp(host: String, port: UInt16) }

    private func target(_ address: String) throws(TrackerError) -> Target {
        guard let parts = URLComponents(string: address), let host = parts.host, !host.isEmpty else {
            throw TrackerError("The tracker's address is not valid.")
        }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard policy.allowsHost(bare) else { throw TrackerError("The tracker's address is not allowed.") }
        switch parts.scheme?.lowercased() {
        case "http", "https": return .http
        case "udp":
            guard let port = parts.port.flatMap({ UInt16(exactly: $0) }), port != 0 else { throw TrackerError("The tracker's address has no port.") }
            return .udp(host: bare, port: port)
        default: throw TrackerError("The tracker's address is not supported.")
        }
    }

    func announce(_ request: AnnounceRequest, to address: String) async throws -> AnnounceResponse {
        do {
            return switch try target(address) {
            case .http: try await http.announce(request, to: address)
            case .udp(let host, let port): try await udp.announce(request, host: host, port: port)
            }
        } catch let error as TrackerError { throw error.hiding(address) }
    }

    func scrape(_ hashes: [Digest20], at address: String) async throws -> ScrapeResponse {
        let hashes = Array(hashes.prefix(Scrape.maximumHashes))
        do {
            return switch try target(address) {
            case .http: try await http.scrape(hashes, at: address)
            case .udp(let host, let port): try await udp.scrape(hashes, host: host, port: port)
            }
        } catch let error as TrackerError { throw error.hiding(address) }
    }
}

/// BEP 3, with compact peers (BEP 23, BEP 7).
final class HTTPTracker: Sendable {
    static let responseLimit = 1024 * 1024

    private let session: URLSession
    private let proxy: TorrentProxy

    init(configure: @Sendable (URLSessionConfiguration) -> Void, policy: NetworkPolicy, userAgent: String, proxy: TorrentProxy = .none) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        proxy.configure(configuration)
        configure(configuration)
        policy.observe(.trackerSession)
        self.proxy = proxy
        session = URLSession(configuration: configuration, delegate: Rules(policy: policy, proxy: proxy), delegateQueue: nil)
    }

    deinit { cancel() }
    func cancel() { session.invalidateAndCancel() }

    /// Redirects stay within http and https. Only a proxy is told a password.
    private final class Rules: NSObject, URLSessionTaskDelegate {
        let policy: NetworkPolicy
        let proxy: TorrentProxy
        init(policy: NetworkPolicy, proxy: TorrentProxy) {
            self.policy = policy
            self.proxy = proxy
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            answer(challenge)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            answer(challenge)
        }

        private func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard challenge.protectionSpace.isProxy(), challenge.previousFailureCount == 0, case .http(let server) = proxy, let user = server.user else {
                return (.performDefaultHandling, nil)
            }
            return (.useCredential, URLCredential(user: user, password: server.password ?? "", persistence: .none))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host(),
                  policy.allowsHost(host), let origin = response.url, !url.isNearer(than: origin)
            else { return nil }
            if case .socks = proxy, TorrentProxy.isThisMac(host) { return nil }
            return proxy.signed(request)
        }
    }

    /// Adds the parameters by hand: `info_hash` is raw bytes, and the query the address already has
    /// (a passkey, perhaps) must stay as it is.
    static func url(_ request: AnnounceRequest, _ address: String) -> URL? {
        var query = "info_hash=\(escape(request.infoHash.bytes))&peer_id=\(escape(request.peerID.bytes))"
            + "&port=\(request.port)&uploaded=\(request.uploaded)&downloaded=\(request.downloaded)&left=\(request.left)"
            + "&compact=1&numwant=\(request.wanted)&key=\(String(format: "%08X", request.key))"
        if let event = request.event.httpValue { query += "&event=\(event)" }
        if let ipv6 = request.ipv6 { query += "&ipv6=\(escape(Data(ipv6.hostText.utf8)))" }
        return url(address, adding: query)
    }

    private static func url(_ address: String, adding query: String) -> URL? {
        let base = address.prefix { $0 != "#" }
        return URL(string: base + (base.contains("?") ? "&" : "?") + query)
    }

    static func escape(_ bytes: Data) -> String {
        bytes.map { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                String(UnicodeScalar(byte))
            default: String(format: "%%%02X", byte)
            }
        }.joined()
    }

    func announce(_ request: AnnounceRequest, to address: String) async throws -> AnnounceResponse {
        guard let url = Self.url(request, address) else { throw TrackerError("The tracker's address is not valid.") }
        return try await answer(from: url, Self.parse)
    }

    func scrape(_ hashes: [Digest20], at address: String) async throws -> ScrapeResponse {
        guard let address = Scrape.address(for: address) else { throw TrackerError("The tracker tells no numbers.") }
        guard let url = Self.url(address, adding: hashes.map { "info_hash=\(Self.escape($0.bytes))" }.joined(separator: "&")) else {
            throw TrackerError("The tracker's address is not valid.")
        }
        return try await answer(from: url) { try Scrape.parse($0, hashes) }
    }

    /// `parse` throws when the body is not a tracker's answer at all.
    private func answer<Answer>(from url: URL, _ parse: (Data) throws -> Result<Answer, TrackerError>) async throws -> Answer {
        var body = Data()
        let status: Int
        do {
            let (bytes, response) = try await session.bytes(for: proxy.signed(URLRequest(url: url)))
            guard let response = response as? HTTPURLResponse else { throw TrackerError("The tracker sent an invalid response.") }
            status = response.statusCode
            guard response.expectedContentLength <= Self.responseLimit else { throw TrackerError("The tracker's response is too large.") }
            for try await byte in bytes {
                body.append(byte)
                guard body.count <= Self.responseLimit else { throw TrackerError("The tracker's response is too large.") }
            }
        } catch let error as TrackerError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // `localizedDescription` can name the address.
            throw TrackerError((error as? URLError)?.code == .timedOut ? "The tracker did not answer in time." : "The tracker could not be reached.")
        }
        // A failure reason may come with any status.
        if let answer = try? parse(body) { return try answer.get() }
        throw TrackerError(status == 200 ? "The tracker sent an invalid response." : "The tracker answered with error \(status).")
    }

    /// Throws when the body is not a tracker's answer at all.
    static func parse(_ body: Data) throws -> Result<AnnounceResponse, TrackerError> {
        let value = try BencodeDecoder.decode(body, limit: responseLimit)
        guard value.dictionaryValue != nil else { throw BencodeError.notADictionary }
        if let reason = value["failure reason"]?.bytesValue {
            return .failure(TrackerError(fromTracker: String(decoding: reason, as: UTF8.self)))
        }
        guard let interval = value["interval"]?.integerValue else { throw BencodeError.unexpectedByte }
        var peers: [PeerAddress] = []
        switch value["peers"] {
        case .bytes(let compact): peers = PeerAddress.compact(compact, isIPv6: false, limit: AnnounceResponse.maximumPeers)
        case .list(let list):
            peers = list.prefix(AnnounceResponse.maximumPeers).compactMap { entry in
                guard let host = entry["ip"]?.stringValue, let port = entry["port"]?.integerValue.flatMap({ UInt16(exactly: $0) }), port != 0
                else { return nil }
                return PeerAddress(host: host, port: port)
            }
        default: break
        }
        if let compact = value["peers6"]?.bytesValue {
            peers += PeerAddress.compact(compact, isIPv6: true, limit: AnnounceResponse.maximumPeers)
        }
        func count(_ key: String) -> Int? { value[key]?.integerValue.flatMap { $0 >= 0 ? Int($0) : nil } }
        return .success(AnnounceResponse(interval: interval, minimumInterval: value["min interval"]?.integerValue, peers: peers,
                                         seeds: count("complete"), leechers: count("incomplete")))
    }
}
