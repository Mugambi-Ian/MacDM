import Foundation
import MacDMModels
import Synchronization

/// How requests to sources go out, taken from the app's settings.
public struct SearchNetwork: Sendable, Equatable {
    public var userAgent: String
    /// As `Settings.proxy`. A proxy that asks for a password is not supported here.
    public var proxy: String
    public var proxyBypass: [String]

    public init(userAgent: String = "MacDM/1.0 (Macintosh)", proxy: String = "", proxyBypass: [String] = []) {
        self.userAgent = userAgent
        self.proxy = proxy
        self.proxyBypass = proxyBypass
    }

    public init(_ settings: Settings) {
        self.init(userAgent: settings.userAgent, proxy: settings.proxy, proxyBypass: settings.proxyBypass)
    }

    func proxyDictionary(for url: URL) -> [AnyHashable: Any]? {
        // Plain http goes only to this Mac or the private network, and there it goes directly: a
        // proxy would see the key.
        if url.scheme?.lowercased() == "http" || SourceAddress.isLocal(host: url.host(percentEncoded: false) ?? "") {
            return [:]
        }
        guard !proxy.isEmpty, let parts = URLComponents(string: proxy), let host = parts.host, !host.isEmpty else { return nil }
        var result: [AnyHashable: Any] = ["ExceptionsList": proxyBypass]
        switch parts.scheme?.lowercased() {
        case "socks5", "socks", "socks5h":
            result["SOCKSEnable"] = 1
            result["SOCKSProxy"] = host
            result["SOCKSPort"] = parts.port ?? 1080
        case "http", "https":
            result["HTTPSEnable"] = 1
            result["HTTPSProxy"] = host
            result["HTTPSPort"] = parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : 80)
        default: return nil
        }
        return result
    }
}

/// One bounded `GET`. Redirects are followed only on the same host, never from https to http, and
/// no error it throws carries the address.
struct SourceFetcher: Sendable {
    static let maximumRedirects = 5

    var configuration: @Sendable () -> URLSessionConfiguration

    enum Reply: Sendable {
        case body(Data, status: Int)
        /// A download address that answers with a redirect to a magnet link.
        case magnet(String)
    }

    func fetch(_ url: URL, limit: Int, network: SearchNetwork, allowsMagnet: Bool,
               timeout: Duration, clock: any Clock<Duration>) async throws(SearchError) -> Reply {
        let result: Result<Reply, SearchError> = await withTaskGroup(of: Result<Reply, SearchError>?.self) { group in
            group.addTask { await load(url, limit: limit, network: network, allowsMagnet: allowsMagnet) }
            group.addTask {
                do {
                    try await clock.sleep(for: timeout)
                    return .failure(.timedOut)
                } catch {
                    return nil
                }
            }
            defer { group.cancelAll() }
            while let next = await group.next() {
                if let next { return next }
            }
            return .failure(.network(code: URLError.cancelled.rawValue))
        }
        return try result.get()
    }

    private func load(_ url: URL, limit: Int, network: SearchNetwork, allowsMagnet: Bool) async -> Result<Reply, SearchError> {
        let configuration = configuration()
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        if let proxy = network.proxyDictionary(for: url) { configuration.connectionProxyDictionary = proxy }

        var request = URLRequest(url: url)
        request.setValue(network.userAgent, forHTTPHeaderField: "User-Agent")
        let collector = Collector(origin: url, limit: limit, allowsMagnet: allowsMagnet)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                collector.begin(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Collector: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var continuation: CheckedContinuation<Result<Reply, SearchError>, Never>?
            var body = Data()
            var redirects = 0
            var failure: SearchError?
            var magnet: String?
        }

        private let state = Mutex(State())
        private let origin: URL
        private let limit: Int
        private let allowsMagnet: Bool

        init(origin: URL, limit: Int, allowsMagnet: Bool) {
            self.origin = origin
            self.limit = limit
            self.allowsMagnet = allowsMagnet
        }

        func begin(_ continuation: CheckedContinuation<Result<Reply, SearchError>, Never>) {
            state.withLock { $0.continuation = continuation }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let follow = state.withLock { state in
                state.redirects += 1
                if let target = newRequest.url, state.redirects <= SourceFetcher.maximumRedirects {
                    if allowsMagnet, target.scheme?.lowercased() == "magnet" {
                        state.magnet = target.absoluteString
                        return false
                    }
                    if mayFollow(target) { return true }
                }
                state.failure = .redirectRefused
                return false
            }
            completionHandler(follow ? newRequest : nil)
            if !follow { task.cancel() }
        }

        private func mayFollow(_ target: URL) -> Bool {
            func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
            let from = origin.scheme?.lowercased()
            let to = target.scheme?.lowercased()
            guard origin.host()?.lowercased() == target.host()?.lowercased(),
                  (try? SourceAddress.check(target)) != nil else { return false }
            if from == to { return port(origin) == port(target) }
            return from == "http" && to == "https"
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard response.expectedContentLength <= Int64(limit) else {
                state.withLock { $0.failure = .tooLarge }
                return completionHandler(.cancel)
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            // Counted after decompression.
            let tooLarge = state.withLock { state in
                guard state.failure == nil else { return false }
                if state.body.count + data.count > limit {
                    state.failure = .tooLarge
                    state.body = Data()
                    return true
                }
                state.body.append(data)
                return false
            }
            if tooLarge { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, result) = state.withLock { state -> (CheckedContinuation<Result<Reply, SearchError>, Never>?, Result<Reply, SearchError>) in
                let continuation = state.continuation
                state.continuation = nil
                if let magnet = state.magnet { return (continuation, .success(.magnet(magnet))) }
                if let failure = state.failure { return (continuation, .failure(failure)) }
                // The error holds the address, key included, so only its code is taken.
                if let error { return (continuation, .failure(.network(code: (error as NSError).code))) }
                guard let response = task.response as? HTTPURLResponse else {
                    return (continuation, .failure(.network(code: URLError.badServerResponse.rawValue)))
                }
                return (continuation, .success(.body(state.body, status: response.statusCode)))
            }
            continuation?.resume(returning: result)
        }
    }
}
