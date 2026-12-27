import Foundation

/// Stands in for web servers on the internet: answers for every host ending in `.remote.invalid`,
/// without any network. What to answer is in the query of the address:
///
/// - `to`: a redirect to that address, with the user and password of `signin` in it if given,
/// - `body`: a page with that text,
/// - `size`: a file of that many zeros, with ranges. Together with `to`, only the first byte is
///   served and every other request is redirected.
public final class RemoteStandIn: URLProtocol {
    /// Call after `LoopbackGuard.install`, which would refuse these hosts.
    public static func install(in configuration: URLSessionConfiguration) {
        configuration.protocolClasses = [RemoteStandIn.self] + (configuration.protocolClasses ?? [])
    }

    public static func url(_ path: String, host: String = "www.remote.invalid", _ options: [String: String]) -> URL {
        URL(string: "http://\(host)/\(path)")!.appending(queryItems: options.sorted { $0.key < $1.key }.map(URLQueryItem.init))
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".remote.invalid") == true
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        guard let url = request.url else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems ?? []
        let options = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        let range = request.value(forHTTPHeaderField: "Range")
        let named = options["to"].map { to in options["signin"].map { to.replacing("://", with: "://\($0)@", maxReplacements: 1) } ?? to }
        if let text = named, let target = URL(string: text), options["size"] == nil || range != "bytes=0-0" {
            guard let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": text]) else { return }
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            return send(response, Data())
        }
        if let size = options["size"].flatMap(Int.init), let bounds = range?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }),
           bounds.count == 2 {
            let last = min(bounds[1], size - 1)
            let headers = ["Content-Range": "bytes \(bounds[0])-\(last)/\(size)", "Content-Length": "\(last - bounds[0] + 1)", "ETag": "\"a\""]
            guard let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
            return send(response, Data(count: last - bounds[0] + 1))
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]) else { return }
        send(response, Data((options["body"] ?? "").utf8))
    }

    private func send(_ response: HTTPURLResponse, _ body: Data) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override public func stopLoading() {}
}
