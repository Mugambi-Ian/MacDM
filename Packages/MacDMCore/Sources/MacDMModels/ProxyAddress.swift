import Foundation

/// Whether the owner's proxy setting names a proxy. When it says something that does not, nothing may be
/// fetched: going without the proxy would show the owner's address to a server that should not see it.
public enum ProxyAddress {
    public enum Kind: Sendable, Equatable { case system, socks, http, unusable }

    public static func kind(_ proxy: String) -> Kind {
        guard !proxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .system }
        guard let parts = URLComponents(string: proxy), parts.host?.isEmpty == false, (1...65_535).contains(parts.port ?? 1) else { return .unusable }
        return switch parts.scheme?.lowercased() {
        case "socks5", "socks", "socks5h": .socks
        case "http", "https": .http
        default: .unusable
        }
    }

    /// Makes every request of the session fail if the setting is unusable.
    public static func refuseIfUnusable(_ proxy: String, in configuration: URLSessionConfiguration) {
        guard kind(proxy) == .unusable else { return }
        configuration.protocolClasses = [RefusedRequest.self] + (configuration.protocolClasses ?? [])
    }

    private final class RefusedRequest: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)) }
        override func stopLoading() {}
    }
}

extension Settings {
    /// What the proxy means for ordinary downloads as things are set now. nil: no proxy is set here.
    public var downloadProxyNote: String? {
        switch ProxyAddress.kind(proxy) {
        case .system: nil
        case .unusable: "This is not the address of a proxy, so nothing is downloaded until it is corrected or cleared."
        case .socks where URLComponents(string: proxy)?.user?.isEmpty == false:
            "Ordinary downloads cannot send a password to a SOCKS proxy: if it asks for one, they fail. They never go around the proxy."
        case .socks, .http: "Ordinary downloads go through this proxy and fail when it cannot be reached."
        }
    }
}
