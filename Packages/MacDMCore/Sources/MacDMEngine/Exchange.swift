import Foundation
import MacDMModels
import os

/// One short request whose answer is needed as a value: probes and fingerprint samples. Follows
/// redirects by the rules of spec/01 section 2.
final class Exchange: NSObject, URLSessionDataDelegate, Sendable {
    struct Reply: Sendable {
        var response: HTTPURLResponse
        /// At most `bodyLimit` bytes.
        var body: Data
        /// Every address before the final one.
        var redirects: [URL]
    }

    enum Failure: Error, Sendable {
        /// `URLError.Code` raw value.
        case transport(Int)
        case tooManyRedirects
        case nearerAddress
        case notHTTP
    }

    private struct State: Sendable {
        var redirects: [URL] = []
        var response: HTTPURLResponse?
        var body = Data()
        var failure: Failure?
        var task: URLSessionTask?
        var isCancelled = false
        var continuation: CheckedContinuation<Result<Reply, Failure>, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let requests: RequestFactory
    private let sessions: SessionMaker
    private let range: Range<Int64>?
    private let bodyLimit: Int

    private init(requests: RequestFactory, sessions: SessionMaker, range: Range<Int64>?, bodyLimit: Int) {
        self.requests = requests
        self.sessions = sessions
        self.range = range
        self.bodyLimit = bodyLimit
    }

    /// The body is not read when `bodyLimit` is 0.
    static func get(_ url: URL, range: Range<Int64>?, bodyLimit: Int = 0, requests: RequestFactory,
                    sessions: SessionMaker) async throws(Failure) -> Reply {
        // Again only when the proxy asks for its password, which it does once for each address; a chain
        // of redirects has no more addresses than this.
        for _ in 0..<SessionMaker.maximumRedirects {
            let reply = try await Exchange(requests: requests, sessions: sessions, range: range, bodyLimit: bodyLimit).run(url).get()
            guard requests.proxyLogin?.isWorthAnotherTry(after: reply.response) == true else { return reply }
        }
        throw .tooManyRedirects
    }

    private func run(_ url: URL) async -> Result<Reply, Failure> {
        let session = sessions.session(delegate: self, queue: SessionMaker.delegateQueue(), idleTimeout: sessions.settings.connectTimeout)
        defer { session.invalidateAndCancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: requests.request(url, range: range, ifRange: nil))
                let isCancelled = state.withLock { state in
                    state.continuation = continuation
                    state.task = task
                    return state.isCancelled
                }
                task.resume()
                if isCancelled { task.cancel() }
            }
        } onCancel: {
            state.withLock { state in
                state.isCancelled = true
                return state.task
            }?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = response.url { requests.jar.store(response, from: url) }
        let isNearer = request.url.map { !requests.mayFollow(from: task.originalRequest?.url, to: $0) } ?? false
        let isAllowed = state.withLock { state in
            if let url = response.url { state.redirects.append(url) }
            if state.redirects.count > SessionMaker.maximumRedirects { state.failure = .tooManyRedirects }
            if isNearer { state.failure = .nearerAddress }
            return state.failure == nil
        }
        guard isAllowed, let url = request.url, url.isWebURL else { return completionHandler(nil) }
        completionHandler(requests.redirected(to: url, range: range, ifRange: nil))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            state.withLock { $0.failure = .notHTTP }
            return completionHandler(.cancel)
        }
        if let url = response.url { requests.jar.store(response, from: url) }
        state.withLock { $0.response = response }
        completionHandler(bodyLimit > 0 && response.statusCode == 206 ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isFull = state.withLock { state in
            state.body.append(data.prefix(bodyLimit - state.body.count))
            return state.body.count >= bodyLimit
        }
        if isFull { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let answer = sessions.answer(challenge)
        completionHandler(answer.0, answer.1)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let answer = sessions.answer(challenge)
        completionHandler(answer.0, answer.1)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, result) = state.withLock { state -> (CheckedContinuation<Result<Reply, Failure>, Never>?, Result<Reply, Failure>) in
            defer {
                state.continuation = nil
                state.task = nil
            }
            let code = (error as? URLError)?.code.rawValue ?? URLError.unknown.rawValue
            if let failure = state.failure { return (state.continuation, .failure(failure)) }
            // Our own cancel after the response is the normal end; a body cut short is not.
            guard let response = state.response, error == nil || code == URLError.cancelled.rawValue, !state.isCancelled else {
                return (state.continuation, .failure(.transport(error == nil ? URLError.badServerResponse.rawValue : code)))
            }
            return (state.continuation, .success(Reply(response: response, body: state.body, redirects: state.redirects)))
        }
        continuation?.resume(returning: result)
    }
}

// MARK: - Probe

/// Learns name, size, range support, and validators of one source (spec/01 section 2).
struct Prober: Sendable {
    static let maximumAttempts = 5

    var requests: RequestFactory
    var sessions: SessionMaker
    var clock: EngineClock
    var jitter: @Sendable () -> Double
    /// False for the Add sheet, where the owner is waiting: network errors are reported at once.
    var retriesNetworkErrors = true

    /// Throws `EngineError`, or `CancellationError`.
    func probe(_ original: URL, index: Int) async throws -> ProbeResult {
        var attempt = 0
        while true {
            attempt += 1
            let failure: EngineError
            var wait = BackOff.delay(attempt: attempt, jitter: jitter())
            do {
                let reply = try await Exchange.get(original, range: 0..<1, requests: requests, sessions: sessions)
                let status = reply.response.statusCode
                guard status == 429 || SourceFailure.isTransient(status: status) else {
                    return try interpret(reply, original: original, index: index)
                }
                failure = .httpStatus(status, host: (reply.response.url ?? original).displayHost)
                if let retryAfter = RetryAfter.parse(reply.response.header("Retry-After")) { wait = retryAfter }
            } catch Exchange.Failure.tooManyRedirects {
                throw EngineError.tooManyRedirects
            } catch Exchange.Failure.nearerAddress {
                throw EngineError.protocolViolation(FetchFailure.nearerAddress)
            } catch Exchange.Failure.notHTTP {
                throw EngineError.protocolViolation("not an HTTP response")
            } catch Exchange.Failure.transport(let code) {
                try Task.checkCancellation()
                failure = .network(code: code, host: original.displayHost)
                guard retriesNetworkErrors, Transport.isTransient(code) else { throw failure }
            }
            if attempt >= Self.maximumAttempts { throw failure }
            try await clock.sleep(wait)
        }
    }

    private func interpret(_ reply: Exchange.Reply, original: URL, index: Int) throws(EngineError) -> ProbeResult {
        let response = reply.response
        let final = response.url ?? original
        var total: Int64?
        var isRanged = false
        switch response.statusCode {
        case 206:
            guard let range = response.contentRange, let bounds = range.bounds else {
                throw .protocolViolation("206 without a valid Content-Range")
            }
            guard bounds.lowerBound == 0 else { throw .protocolViolation("Content-Range starts at \(bounds.lowerBound), not 0") }
            total = range.total
            isRanged = total != nil
        case 200:
            total = response.contentLength
        case 416:
            guard response.contentRange?.total == 0 else { throw .httpStatus(416, host: final.displayHost) }
            total = 0
            isRanged = true
        default:
            throw SourceFailure.error(status: response.statusCode, host: final.displayHost)
        }
        if response.isEncoded {
            // Offsets and lengths would count encoded bytes, which are not what gets saved.
            total = nil
            isRanged = false
        }
        let name = ResponseName.derive(disposition: response.header("Content-Disposition"), contentType: response.header("Content-Type"),
                                       finalURL: final, originalURL: original)
        return ProbeResult(sourceIndex: index, fileName: name, total: total, isRanged: isRanged, etag: response.header("ETag"),
                           lastModified: response.header("Last-Modified"), contentType: response.header("Content-Type"),
                           finalURL: final, redirects: reply.redirects)
    }
}

extension ProbeResult {
    var validators: Validators { Validators(etag: etag, lastModified: lastModified) }

    /// Whether the link leads to a web page and not to the file, which had `total` bytes. The name and
    /// type are those the file is known by.
    func isPage(insteadOf total: Int64?, name: String, contentType known: String? = nil) -> Bool {
        WebPage.isPage(contentType: contentType) && WebPage.isExcluded(contentType: known, name: name) && (total == nil || self.total != total)
    }
}

/// Reads a small range for comparison with another source or with the part file.
struct Sampler: Sendable {
    static let length: Int64 = 16 * 1024
    var requests: RequestFactory
    var sessions: SessionMaker
    var clock: EngineClock
    var jitter: @Sendable () -> Double

    /// Section 11 step 2: the start of the file and, from 1 MiB on, its middle.
    static func ranges(total: Int64) -> [Range<Int64>] {
        let first = 0..<min(length, total)
        guard total >= 1024 * 1024 else { return [first] }
        let middle = SegmentMap.alignDown(total / 2)
        return [first, middle..<min(middle + length, total)]
    }

    func read(_ url: URL, range: Range<Int64>, total: Int64) async throws -> Data {
        for attempt in 1... {
            var wait = BackOff.delay(attempt: attempt, jitter: jitter())
            do throws(Exchange.Failure) {
                let reply = try await Exchange.get(url, range: range, bodyLimit: Int(range.count), requests: requests, sessions: sessions)
                let found = reply.response.contentRange
                if reply.response.statusCode == 206, !reply.response.isEncoded, found?.bounds?.lowerBound == range.lowerBound,
                   found?.total == total, reply.body.count == range.count { return reply.body }
                guard [429, 503].contains(reply.response.statusCode) else { break }
                if let retryAfter = RetryAfter.parse(reply.response.header("Retry-After")) { wait = retryAfter }
            } catch {
                try Task.checkCancellation()
            }
            if attempt >= 3 { break }
            try await clock.sleep(wait)
        }
        throw EngineError.protocolViolation("a sample could not be read")
    }
}

// MARK: - Classification (spec/01 section 8.1)

enum SourceFailure {
    static func isTransient(status: Int) -> Bool { status == 408 || status == 425 || (500...599).contains(status) }

    static func error(status: Int, host: String) -> EngineError {
        switch status {
        case 401, 407: .authenticationRequired(host: host)
        case 403, 410: .linkExpired(host: host)
        default: .httpStatus(status, host: host)
        }
    }
}

enum Transport {
    static func isOffline(_ code: Int) -> Bool {
        [URLError.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains { $0.rawValue == code }
    }

    static func isHandshake(_ code: Int) -> Bool { code == URLError.secureConnectionFailed.rawValue }

    /// Errors no amount of waiting will fix.
    static func isTransient(_ code: Int) -> Bool {
        ![URLError.unsupportedURL, .badURL, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
          .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
          .appTransportSecurityRequiresSecureConnection].contains { $0.rawValue == code }
    }
}
