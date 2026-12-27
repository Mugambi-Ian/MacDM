import Foundation

/// The rules for a source's address (spec/13 section 18 item 2).
public enum SourceAddress {
    static let maximumBytes = 4 * 1024
    static let maximumKeyBytes = 1_024

    public struct Parsed: Sendable, Equatable {
        /// Without `apikey`, `t`, `q`, or a fragment.
        public var url: URL
        /// An `apikey` found in what was typed. It belongs in the secret store, not in the address.
        public var apiKey: String?
    }

    /// Reads what the owner typed. An address without a scheme is taken as `https`.
    public static func parse(_ text: String) throws(SearchError) -> Parsed {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumBytes else { throw .invalidAddress }
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        guard var parts = URLComponents(string: trimmed), parts.user == nil, parts.password == nil else {
            throw .invalidAddress
        }
        var key: String?
        if let items = parts.percentEncodedQueryItems {
            var kept: [URLQueryItem] = []
            for item in items {
                switch item.name.lowercased() {
                case "apikey": key = item.value?.removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 } ?? key
                case "t", "q": continue
                default: kept.append(item)
                }
            }
            parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        }
        parts.fragment = nil
        guard let url = parts.url else { throw .invalidAddress }
        try check(url)
        return Parsed(url: url, apiKey: key)
    }

    /// Whether a request may be sent to this address at all.
    public static func check(_ url: URL) throws(SearchError) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(percentEncoded: false), !host.isEmpty,
              url.user() == nil, url.password() == nil else { throw .invalidAddress }
        if scheme == "http", !isLocal(host: host) { throw .insecureAddress }
    }

    /// A `.torrent` address from a result: a bounded web address without a sign-in in it.
    static func checkDownload(_ url: URL) throws(SearchError) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host()?.isEmpty == false, url.user() == nil, url.password() == nil,
              url.absoluteString.utf8.count <= MagnetLink.maximumBytes else { throw .invalidAddress }
    }

    /// This Mac, or a literal address in a private or link-local range. Names are not resolved: what a
    /// name points to can change between the check and the request.
    public static func isLocal(host: String) -> Bool {
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
        if let octets = ipv4(host) { return isPrivate(octets) }
        guard host.contains(":") else { return false }
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }
        if bytes[0] & 0xfe == 0xfc { return true }
        if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { return true }
        // IPv4 mapped.
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return isPrivate(Array(bytes[12...]))
        }
        return false
    }

    /// Only four plain decimal numbers: shorthand, hexadecimal, and leading zeros, which the resolver
    /// may read as octal, are not addresses here.
    private static func ipv4(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { part -> UInt8? in
            guard part.allSatisfy({ $0.isASCII && $0.isNumber }), part == "0" || !part.hasPrefix("0") else { return nil }
            return UInt8(part)
        }
        return octets.count == 4 ? octets : nil
    }

    private static func isPrivate(_ o: [UInt8]) -> Bool {
        o[0] == 127 || o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1]))
            || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
    }

    /// The request address: the base address and these parameters, encoded so that `+`, `&`, and `=`
    /// stay what they are.
    static func request(_ base: URL, parameters: [(String, String)]) throws(SearchError) -> URL {
        try check(base)
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: true) else { throw .invalidAddress }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var items = (parts.percentEncodedQueryItems ?? []).filter { !["t", "q", "apikey"].contains($0.name.lowercased()) }
        for (name, value) in parameters {
            items.append(URLQueryItem(name: name, value: value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""))
        }
        parts.percentEncodedQueryItems = items
        parts.fragment = nil
        guard let url = parts.url else { throw .invalidAddress }
        return url
    }
}
