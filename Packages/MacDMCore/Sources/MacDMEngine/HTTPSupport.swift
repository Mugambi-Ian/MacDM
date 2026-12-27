import Foundation
import MacDMModels
import os
import UniformTypeIdentifiers

let engineLog = Logger(subsystem: "local.macdm.app", category: "engine")

/// `Content-Range`: `bytes 0-9/100`, `bytes 0-9/*`, or `bytes */100`.
struct ContentRange: Equatable {
    /// Inclusive, as in the header.
    var bounds: ClosedRange<Int64>?
    var total: Int64?

    init?(_ header: String) {
        let parts = header.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let halves = parts[1].split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        if halves[1] != "*" {
            guard let total = Self.number(halves[1]) else { return nil }
            self.total = total
        }
        if halves[0] == "*" { return }
        let ends = halves[0].split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, let first = Self.number(ends[0]), let last = Self.number(ends[1]), first <= last,
              last < .max, total.map({ last < $0 }) ?? true else { return nil }
        bounds = first...last
    }

    private static func number(_ text: Substring) -> Int64? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(text)
    }
}

enum RetryAfter {
    static let cap: Duration = .seconds(120)

    /// Seconds or an HTTP date; capped.
    static func parse(_ header: String?, now: Date = .now) -> Duration? {
        guard let text = header?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.utf8.allSatisfy({ (48...57).contains($0) }) { return min(cap, .seconds(Int(text) ?? 120)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text).map { min(cap, .seconds(max(0, $0.timeIntervalSince(now)))) }
    }
}

extension HTTPURLResponse {
    func header(_ name: String) -> String? { value(forHTTPHeaderField: name) }

    var contentRange: ContentRange? { header("Content-Range").flatMap(ContentRange.init) }

    /// Present only when it is a plain number. `expectedContentLength` cannot be told apart from
    /// "unknown" reliably once a body has been decoded.
    var contentLength: Int64? { header("Content-Length").flatMap { Int64($0) }.flatMap { $0 >= 0 ? $0 : nil } }

    var isEncoded: Bool {
        let encoding = header("Content-Encoding")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return !encoding.isEmpty && encoding != "identity"
    }
}

/// `ETag` and `Last-Modified` of one source.
struct Validators: Sendable, Equatable {
    var etag: String?
    var lastModified: String?

    var strongETag: String? { etag.flatMap { $0.hasPrefix("W/") || $0.isEmpty ? nil : $0 } }
    var ifRange: String? { strongETag ?? lastModified }

    enum Comparison { case same, unknown, different }

    /// Strong tags decide when both sides have one; otherwise the dates do.
    func compare(_ other: Validators) -> Comparison {
        if let a = strongETag, let b = other.strongETag { return a == b ? .same : .different }
        if let a = lastModified, let b = other.lastModified { return a == b ? .same : .different }
        return .unknown
    }
}

// MARK: - File names

/// Tells the sign-in page of a website from the file that a link used to lead to.
enum WebPage {
    private static let types: Set<String> = ["text/html", "application/xhtml+xml"]
    /// Names of pages, and of the programs that make them.
    private static let suffixes: Set<String> = ["html", "htm", "xhtml", "xht", "shtml", "mhtml", "php", "asp", "aspx", "jsp", "jspx", "cgi", "do"]

    static func isPage(contentType: String?) -> Bool {
        types.contains(contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? "")
    }

    /// Whether a file is known to be something else: by the type it came with or, without one, by its name.
    static func isExcluded(contentType: String?, name: String) -> Bool {
        if let contentType, !contentType.isEmpty { return !isPage(contentType: contentType) }
        // A second part file of the same name has a number at its end.
        let suffix = (name.replacing(/\ \([0-9]+\)$/, with: "") as NSString).pathExtension.lowercased()
        return !suffix.isEmpty && !suffixes.contains(suffix)
    }
}

enum ResponseName {
    /// Section 2 step 5. The result is always safe to use as one path component.
    static func derive(disposition: String?, contentType: String?, finalURL: URL, originalURL: URL) -> String {
        let candidates = [disposition.flatMap(fileName(fromDisposition:)), pathName(finalURL), pathName(originalURL)]
        let raw = candidates.compactMap(\.self).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let name = FileName.sanitise(raw ?? FileName.fallback)
        guard FileName.split(name).suffix.isEmpty,
              let mime = contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces),
              let type = UTType(mimeType: mime), let suffix = type.preferredFilenameExtension else { return name }
        return FileName.sanitise("\(name).\(suffix)")
    }

    private static func pathName(_ url: URL) -> String? {
        let name = url.lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// `filename*` (RFC 5987), then `filename`.
    static func fileName(fromDisposition header: String) -> String? {
        let parameters = parameters(of: header)
        if let extended = parameters["filename*"], let name = decodeExtended(extended), !name.isEmpty { return name }
        guard let plain = parameters["filename"], !plain.isEmpty else { return nil }
        // Header bytes may arrive as Latin-1 although the server sent UTF-8.
        if plain.unicodeScalars.contains(where: { $0.value > 127 }), let bytes = plain.data(using: .isoLatin1),
           let text = String(data: bytes, encoding: .utf8) { return text }
        return plain
    }

    private static func parameters(of header: String) -> [String: String] {
        var result: [String: String] = [:]
        var rest = Substring(header.prefix(8192))
        // Skip the disposition type.
        guard let semicolon = rest.firstIndex(of: ";") else { return [:] }
        rest = rest[rest.index(after: semicolon)...]
        while !rest.isEmpty {
            rest = rest.drop { $0 == ";" || $0.isWhitespace }
            guard let equals = rest.firstIndex(where: { $0 == "=" || $0 == ";" }) else { break }
            let key = rest[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard rest[equals] == "=" else { rest = rest[equals...]; continue }
            rest = rest[rest.index(after: equals)...].drop(while: \.isWhitespace)
            var value = ""
            if rest.first == "\"" {
                rest.removeFirst()
                while let character = rest.popFirst(), character != "\"" {
                    if character == "\\", let escaped = rest.popFirst() { value.append(escaped) } else { value.append(character) }
                }
                rest = rest.drop { $0 != ";" }
            } else {
                let end = rest.firstIndex(of: ";") ?? rest.endIndex
                value = rest[..<end].trimmingCharacters(in: .whitespaces)
                rest = rest[end...]
            }
            if result[key] == nil { result[key] = value }
        }
        return result
    }

    private static func decodeExtended(_ value: String) -> String? {
        let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let encoding = CFStringConvertIANACharSetNameToEncoding(String(parts[0]) as CFString)
        guard encoding != kCFStringEncodingInvalidId else { return nil }
        var bytes = Data()
        var rest = parts[2].utf8[...]
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "%") else { bytes.append(byte); continue }
            guard rest.count >= 2, let text = String(rest.prefix(2)), let decoded = UInt8(text, radix: 16) else { return nil }
            bytes.append(decoded)
            rest = rest.dropFirst(2)
        }
        return String(data: bytes, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
    }
}

// MARK: - Cookies and request headers

extension URL {
    /// Scheme is considered only to keep secrets from being sent in the clear.
    fileprivate func accepts(secretsOf origin: URL) -> Bool {
        guard let host = host()?.lowercased(), host == origin.host()?.lowercased() else { return false }
        return !(origin.scheme?.lowercased() == "https" && scheme?.lowercased() != "https")
    }

    /// Same host and port. Moving from http to https on the usual ports keeps the secrets.
    package func keepsSecrets(of origin: URL) -> Bool {
        guard accepts(secretsOf: origin) else { return false }
        return effectivePort == origin.effectivePort || (origin.effectivePort == 80 && effectivePort == 443)
    }

    /// `https://host:port/`; nil for anything but a web address.
    fileprivate var originOnly: String? {
        guard isWebURL, var parts = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return nil }
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    fileprivate var effectivePort: Int { port ?? (scheme?.lowercased() == "https" ? 443 : 80) }

    /// Host, with the port when it is not the usual one: the unit that limits and profiles apply to.
    var hostKey: String {
        let host = host()?.lowercased() ?? "?"
        let usual = scheme?.lowercased() == "https" ? 443 : 80
        return effectivePort == usual ? host : "\(host):\(effectivePort)"
    }

    var displayHost: String { host()?.lowercased() ?? "?" }
}

/// The job's cookies (spec/01 section 10). A cookie goes only to the host that set it; those from
/// the job's secret go only to the job's original host.
final class CookieJar: Sendable {
    private struct Entry: Sendable {
        var name: String
        var value: String
        var setBy: URL
        var secureOnly: Bool
    }

    private let entries: OSAllocatedUnfairLock<[Entry]>

    init(seed: String?, origin: URL) {
        let pairs = (seed ?? "").split(separator: ";").compactMap { pair -> Entry? in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard parts.count == 2, !name.isEmpty else { return nil }
            return Entry(name: name, value: parts[1].trimmingCharacters(in: .whitespacesAndNewlines), setBy: origin, secureOnly: false)
        }
        entries = OSAllocatedUnfairLock(initialState: pairs)
    }

    private init(_ entries: [Entry]) { self.entries = OSAllocatedUnfairLock(initialState: entries) }

    /// A copy without the cookies of the site of `origin`.
    func forgetting(_ origin: URL) -> CookieJar {
        CookieJar(entries.withLock { $0 }.filter { !origin.keepsSecrets(of: $0.setBy) })
    }

    /// Takes the `Set-Cookie` headers of a response from `url`.
    func store(_ response: HTTPURLResponse, from url: URL) {
        guard let host = url.host()?.lowercased(), let header = response.header("Set-Cookie") else { return }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url).prefix(100) {
            let domain = cookie.domain.lowercased().trimmingPrefix(".")
            guard host == domain || (domain.contains(".") && host.hasSuffix("." + domain)) else { continue }
            let entry = Entry(name: cookie.name, value: cookie.value, setBy: url, secureOnly: cookie.isSecure)
            let expired = cookie.expiresDate.map { $0 <= .now } ?? false
            entries.withLock { entries in
                entries.removeAll { $0.name == entry.name && $0.setBy.host()?.lowercased() == host }
                if !expired, entries.count < 500 { entries.append(entry) }
            }
        }
    }

    func header(for url: URL) -> String? {
        let pairs = entries.withLock { entries in
            entries.filter { url.accepts(secretsOf: $0.setBy) && (!$0.secureOnly || url.scheme?.lowercased() == "https") }
                .map { "\($0.name)=\($0.value)" }
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }
}

/// Signs in to the owner's HTTP proxy for plain `http` addresses. For those macOS passes a proxy's `407`
/// on as the answer and never asks the session delegate, which it does for `https`
/// (`SessionMaker.answer`).
///
/// The header is sent only to an address that has answered `407`, only over `http`, and never to one
/// that is reached without the proxy: a server must not learn the proxy's password.
final class ProxyLogin: Sendable {
    private let authorization: String
    private let bypass: [String]
    private let demanded = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    init(user: String, password: String, bypass: [String]) {
        authorization = JobSecrets.basic(user: user, password: password)
        self.bypass = bypass.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
    }

    func header(for url: URL) -> String? {
        guard goesThroughProxy(url), demanded.withLock({ $0.contains(Self.key(url)) }) else { return nil }
        return authorization
    }

    /// True when `url` should be asked again, now with the password: once for each address.
    func isWorthAnotherTry(after response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 407, let url = response.url, goesThroughProxy(url) else { return false }
        return demanded.withLock { $0.insert(Self.key(url)).inserted }
    }

    private static func key(_ url: URL) -> String { "\(url.host()?.lowercased() ?? ""):\(url.effectivePort)" }

    /// In doubt, false.
    func goesThroughProxy(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host()?.lowercased() else { return false }
        let isAddress = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") { return false }
        return !bypass.contains { entry in
            if entry.contains("/") { return isAddress }
            let name = entry.hasPrefix("*") ? String(entry.dropFirst()) : entry
            return name.contains("*") || host == name || host.hasSuffix(name.hasPrefix(".") ? name : "." + name)
                || (entry.hasPrefix("*") && host.hasSuffix(name)) || (isAddress && host.hasPrefix(name))
        }
    }
}

/// Sign-ins that servers put into the addresses they redirect to. Each is used for exactly that address,
/// which later requests of the same run ask again, and is never written anywhere: a restart gets the
/// address, and the sign-in with it, from the first server again.
final class RedirectLogins: Sendable {
    private let known = OSAllocatedUnfairLock<[URL: String]>(initialState: [:])

    /// Returns the address without the sign-in.
    func take(_ url: URL) -> URL {
        let (clean, authorization) = url.separatingUserInfo()
        if let authorization { known.withLock { $0[clean] = authorization } }
        return clean
    }

    func authorization(for url: URL) -> String? { known.withLock { $0[url] } }
}

/// Builds every request of a job, so that probes, segments, and redirects follow the same rules.
struct RequestFactory: Sendable {
    /// Sent to this host only.
    struct Credential: Sendable {
        var origin: URL
        var authorization: String
    }

    var jar: CookieJar
    var credentials: [Credential]
    var context: RequestContext
    var userAgent: String
    /// nil: no proxy, or none that needs a password.
    var proxyLogin: ProxyLogin?
    var refusesNearerAddresses = false
    /// The link the job was added for and its mirrors. Only these get the job's own headers and the
    /// whole Referer.
    var origins: [URL] = []
    var redirectLogins = RedirectLogins()

    /// The request that follows a redirect to `url`. Never ask for `url` itself: it may hold a password.
    func redirected(to url: URL, range: Range<Int64>?, ifRange: String?) -> URLRequest {
        request(redirectLogins.take(url), range: range, ifRange: ifRange)
    }

    /// Whether a request for `origin` may go on to `target`. Ask before `target` is contacted.
    func mayFollow(from origin: URL?, to target: URL) -> Bool {
        guard refusesNearerAddresses else { return true }
        return origin.map { !target.isNearer(than: $0) } ?? false
    }

    func request(_ url: URL, range: Range<Int64>?, ifRange: String?) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpShouldHandleCookies = false
        request.setValue(context.userAgent ?? userAgent, forHTTPHeaderField: "User-Agent")
        let isOwn = origins.contains { url.keepsSecrets(of: $0) }
        if let referer = context.referer?.separatingUserInfo().url, let text = isOwn ? referer.absoluteString : referer.originOnly {
            request.setValue(text, forHTTPHeaderField: "Referer")
        }
        // They may hold a key, whatever they are called.
        for header in context.headers where isOwn && !header.isReserved && !header.isSecret && Self.isValid(header) {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        if let cookie = jar.header(for: url) { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let credential = credentials.first(where: { url.keepsSecrets(of: $0.origin) }) {
            request.setValue(credential.authorization, forHTTPHeaderField: "Authorization")
        } else if let authorization = redirectLogins.authorization(for: url) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        if let proxy = proxyLogin?.header(for: url) { request.setValue(proxy, forHTTPHeaderField: "Proxy-Authorization") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
        if range != nil, let ifRange { request.setValue(ifRange, forHTTPHeaderField: "If-Range") }
        return request
    }

    /// "Update Link": the new address takes over the old one's standing as an original host.
    /// The secrets of the old one stay with it, and are forgotten when the new one is another site.
    func movingSecrets(from old: URL, to new: URL, authorization: String?) -> RequestFactory {
        var result = self
        result.origins = origins.map { $0 == old ? new : $0 }
        if !new.keepsSecrets(of: old) {
            result.jar = jar.forgetting(old)
            result.credentials.removeAll { $0.origin == old }
        }
        if let authorization {
            result.credentials.removeAll { old.keepsSecrets(of: $0.origin) || new.keepsSecrets(of: $0.origin) }
            result.credentials.insert(Credential(origin: new, authorization: authorization), at: 0)
        }
        return result
    }

    private static func isValid(_ header: HTTPHeader) -> Bool {
        !header.name.isEmpty && header.name.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != UInt8(ascii: ":") }
            && !header.value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }
}

// MARK: - Sessions

/// Keeps its dispatch queue alive, which `OperationQueue` does not do. Its only property never changes.
private final class DelegateQueue: OperationQueue, @unchecked Sendable {
    private let backing = DispatchQueue(label: "local.macdm.engine.connection", qos: .userInitiated)

    override init() {
        super.init()
        maxConcurrentOperationCount = 1
        underlyingQueue = backing
    }
}

/// Makes one session per connection (spec/01 section 3).
struct SessionMaker: Sendable {
    var factory: SessionFactory
    var settings: EngineSettings
    var proxyPassword: String?

    static let maximumRedirects = 10

    func session(delegate: any URLSessionDelegate, queue: OperationQueue, idleTimeout: Int) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = TimeInterval(max(1, idleTimeout))
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        // With `true`, a refused connection waits for ever and is never reported, so the engine could
        // neither back off (section 6.3) nor notice that the network is gone (section 8.1).
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
        if let proxy = proxyDictionary() { configuration.connectionProxyDictionary = proxy }
        ProxyAddress.refuseIfUnusable(settings.proxy, in: configuration)
        return factory.makeSession(configuration, delegate, queue)
    }

    /// A serial queue on its own dispatch queue, so that waiting in it for the speed limit does not
    /// use up the threads other connections need.
    static func delegateQueue() -> OperationQueue {
        DelegateQueue()
    }

    private var proxyURL: URLComponents? {
        guard !settings.proxy.isEmpty, let parts = URLComponents(string: settings.proxy), parts.host?.isEmpty == false else { return nil }
        return parts
    }

    /// nil: the system's proxy settings, or a setting that cannot be used and lets nothing through.
    func proxyDictionary() -> [AnyHashable: Any]? {
        guard let proxy = proxyURL, let host = proxy.host else { return nil }
        var result: [AnyHashable: Any] = ["ExceptionsList": settings.proxyBypass]
        switch proxy.scheme?.lowercased() {
        case "socks5", "socks", "socks5h":
            result["SOCKSEnable"] = 1
            result["SOCKSProxy"] = host
            result["SOCKSPort"] = proxy.port ?? 1080
        case "http", "https":
            let port = proxy.port ?? (proxy.scheme?.lowercased() == "https" ? 443 : 80)
            for kind in ["HTTP", "HTTPS"] {
                result["\(kind)Enable"] = 1
                result["\(kind)Proxy"] = host
                result["\(kind)Port"] = port
            }
        default: return nil
        }
        return result
    }

    /// For `http` addresses; see `ProxyLogin`.
    func proxyLogin() -> ProxyLogin? {
        guard let proxy = proxyURL, ["http", "https"].contains(proxy.scheme?.lowercased()),
              let user = proxy.user, let proxyPassword else { return nil }
        return ProxyLogin(user: user, password: proxyPassword, bypass: settings.proxyBypass)
    }

    /// Only a proxy's password is ever answered; a server's `401` comes back as a response, and
    /// certificates get the system's evaluation.
    func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.isProxy(), challenge.previousFailureCount == 0,
              let user = proxyURL?.user, let proxyPassword else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(user: user, password: proxyPassword, persistence: .none))
    }
}
