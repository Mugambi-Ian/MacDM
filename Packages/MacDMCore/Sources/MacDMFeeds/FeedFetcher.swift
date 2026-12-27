import Foundation
import MacDMModels
import Synchronization

/// One conditional `GET` of a feed (spec/10 section 2).
struct FeedFetcher: Sendable {
    static let timeout: TimeInterval = 20
    /// Longest a whole fetch may take, however steadily the bytes trickle in.
    static let totalTimeout: TimeInterval = 60
    static let maximumBytes = 10 * 1024 * 1024
    static let maximumRedirects = 10
    static let accept = "application/rss+xml, application/atom+xml, application/xml;q=0.9, */*;q=0.5"

    var configuration: @Sendable () -> URLSessionConfiguration = { .ephemeral }

    struct Response: Sendable {
        /// nil for `304`.
        var body: Data?
        var etag: String?
        var lastModified: String?
        /// Set when the chain of redirects began with permanent ones.
        var movedTo: URL?
        /// Relative addresses in the document resolve against this.
        var finalURL: URL
    }

    func fetch(_ url: URL, etag: String?, lastModified: String?, userAgent: String, proxy: String,
               proxyBypass: [String]) async throws(FeedError) -> Response {
        guard url.isWebURL else { throw .network(code: URLError.unsupportedURL.rawValue) }
        let (address, authorization) = url.separatingUserInfo()

        let configuration = configuration()
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.totalTimeout
        configuration.waitsForConnectivity = false
        if let dictionary = Self.proxyDictionary(proxy, bypass: proxyBypass) {
            configuration.connectionProxyDictionary = dictionary
        }
        ProxyAddress.refuseIfUnusable(proxy, in: configuration)

        let request = Self.request(address, etag: etag, lastModified: lastModified, userAgent: userAgent,
                                   authorization: authorization)
        let collector = Collector(origin: address, authorization: authorization)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        let result: Result<Response, FeedError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                collector.begin(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return try result.get()
    }

    static func request(_ url: URL, etag: String?, lastModified: String?, userAgent: String,
                        authorization: String?) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        return request
    }

    /// nil: the system's proxy settings. A proxy that asks for a password is not supported here.
    static func proxyDictionary(_ proxy: String, bypass: [String]) -> [AnyHashable: Any]? {
        guard !proxy.isEmpty, let parts = URLComponents(string: proxy), let host = parts.host, !host.isEmpty else { return nil }
        var result: [AnyHashable: Any] = ["ExceptionsList": bypass]
        switch parts.scheme?.lowercased() {
        case "socks5", "socks", "socks5h":
            result["SOCKSEnable"] = 1
            result["SOCKSProxy"] = host
            result["SOCKSPort"] = parts.port ?? 1080
        case "http", "https":
            for kind in ["HTTP", "HTTPS"] {
                result["\(kind)Enable"] = 1
                result["\(kind)Proxy"] = host
                result["\(kind)Port"] = parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : 80)
            }
        default: return nil
        }
        return result
    }

    private final class Collector: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var continuation: CheckedContinuation<Result<Response, FeedError>, Never>?
            var body = Data()
            var redirects = 0
            var onlyPermanent = true
            var movedTo: URL?
            var failure: FeedError?
        }

        private let state = Mutex(State())
        private let origin: URL
        private let authorization: String?

        init(origin: URL, authorization: String?) {
            self.origin = origin
            self.authorization = authorization
        }

        func begin(_ continuation: CheckedContinuation<Result<Response, FeedError>, Never>) {
            state.withLock { $0.continuation = continuation }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let target = newRequest.url, target.isWebURL else {
                state.withLock { $0.failure = .network(code: URLError.unsupportedURL.rawValue) }
                completionHandler(nil)
                return task.cancel()
            }
            // The feed's server must not make MacDM ask something on the owner's network or this Mac.
            guard !target.isNearer(than: origin) else {
                state.withLock { $0.failure = .nearerAddress }
                completionHandler(nil)
                return task.cancel()
            }
            let allowed = state.withLock { state in
                state.redirects += 1
                if state.redirects > FeedFetcher.maximumRedirects {
                    state.failure = .network(code: URLError.httpTooManyRedirects.rawValue)
                    return false
                }
                state.onlyPermanent = state.onlyPermanent && [301, 308].contains(response.statusCode)
                if state.onlyPermanent { state.movedTo = target }
                return true
            }
            guard allowed else {
                completionHandler(nil)
                return task.cancel()
            }
            var next = newRequest
            // The sign-in belongs to the address the owner typed, and never goes anywhere else.
            next.setValue(sameOrigin(target) ? authorization : nil, forHTTPHeaderField: "Authorization")
            completionHandler(next)
        }

        private func sameOrigin(_ other: URL) -> Bool {
            func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
            return origin.scheme?.lowercased() == other.scheme?.lowercased()
                && origin.host()?.lowercased() == other.host()?.lowercased() && port(origin) == port(other)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard response.expectedContentLength <= Int64(FeedFetcher.maximumBytes) else {
                state.withLock { $0.failure = .tooLarge }
                return completionHandler(.cancel)
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            // Counted after decompression, so a small compressed reply cannot grow without bound.
            let tooLarge = state.withLock { state in
                guard state.failure == nil else { return false }
                if state.body.count + data.count > FeedFetcher.maximumBytes {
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
            let (continuation, result) = state.withLock { state -> (CheckedContinuation<Result<Response, FeedError>, Never>?, Result<Response, FeedError>) in
                let continuation = state.continuation
                state.continuation = nil
                if let failure = state.failure { return (continuation, .failure(failure)) }
                if let error { return (continuation, .failure(.network(code: (error as NSError).code))) }
                guard let response = task.response as? HTTPURLResponse else {
                    return (continuation, .failure(.network(code: URLError.badServerResponse.rawValue)))
                }
                let final = response.url ?? origin
                switch response.statusCode {
                case 200:
                    return (continuation, .success(Response(
                        body: state.body, etag: Self.header(response, "ETag"),
                        lastModified: Self.header(response, "Last-Modified"), movedTo: state.movedTo, finalURL: final)))
                case 304:
                    return (continuation, .success(Response(movedTo: state.movedTo, finalURL: final)))
                default:
                    return (continuation, .failure(.httpStatus(response.statusCode)))
                }
            }
            continuation?.resume(returning: result)
        }

        /// A validator worth sending back: short and printable.
        private static func header(_ response: HTTPURLResponse, _ name: String) -> String? {
            guard let value = response.value(forHTTPHeaderField: name), !value.isEmpty, value.utf8.count <= 1_024,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
            return value
        }
    }
}
