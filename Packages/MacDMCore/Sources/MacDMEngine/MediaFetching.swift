import Foundation
import MacDMModels
import os

// Fetches of whole addresses and byte ranges for modules that keep their own books: stream pieces
// (spec/08 section 3.4) and, later, web seeds. The rules are those of ordinary downloads: the same
// headers, cookies, credentials, proxy, limits, and classification of errors.

/// What a `FetchConnection` has just received.
package struct FetchReply: Sendable, Equatable {
    /// After redirects.
    package var url: URL
    /// Bytes delivered.
    package var bytes: Int64
    /// Size of the whole file; known for ranges only.
    package var total: Int64?
    /// Usable in `If-Range`: a strong `ETag`, else `Last-Modified`.
    package var validator: String?
    package var contentType: String?
}

package enum FetchFailure: Error, Sendable, Equatable {
    /// The calling task was cancelled, or the connection was closed.
    case stopped
    case http(status: Int, retryAfter: Duration?)
    /// `code` is a `URLError.Code` raw value.
    case transport(code: Int)
    /// The body broke off although the transport reported no error.
    case endedEarly
    case tooManyRedirects
    case protocolViolation(String)
    /// The file is not the one `ifRange` stands for.
    case resourceChanged
    /// The body is longer than the caller allows.
    case tooLarge
    /// An address on a nearer network than the one it comes from. It was not contacted.
    case addressNotAllowed
    case disk(errno: Int32)

    static let nearerAddress = "it points to an address on the local network or this Mac"

    /// What spec/01 section 8.1 says to do about it.
    package enum Verdict: Sendable, Equatable {
        case stop
        /// Try again after a back-off.
        case retry
        /// The server takes fewer connections than it is given.
        case refused(retryAfter: Duration?)
        /// `401`, `403`, `410`: a fresh address may help.
        case expired
        /// There is no network. Retry, but not for ever.
        case offline
        case fatal
        case disk(errno: Int32)
    }

    package var verdict: Verdict {
        switch self {
        case .stopped: .stop
        case .http(let status, let retryAfter) where status == 429 || status == 503: .refused(retryAfter: retryAfter)
        case .http(let status, _) where SourceFailure.isTransient(status: status): .retry
        case .http(let status, _): [401, 403, 410].contains(status) ? .expired : .fatal
        case .transport(let code): Transport.isOffline(code) ? .offline : Transport.isTransient(code) ? .retry : .fatal
        // Worth another try; the caller counts them.
        case .endedEarly, .protocolViolation: .retry
        case .tooManyRedirects, .resourceChanged, .tooLarge, .addressNotAllowed: .fatal
        case .disk(let code): .disk(errno: code)
        }
    }

    /// The same failure as the owner sees it.
    package func engineError(for url: URL) -> EngineError {
        switch self {
        case .stopped: .network(code: URLError.cancelled.rawValue, host: url.displayHost)
        case .http(let status, _): SourceFailure.error(status: status, host: url.displayHost)
        case .transport(let code): .network(code: code, host: url.displayHost)
        case .endedEarly: .protocolViolation("the server closes the connection before the end of the file")
        case .tooManyRedirects: .tooManyRedirects
        case .protocolViolation(let detail): .protocolViolation(detail)
        case .resourceChanged: .resourceChanged
        case .tooLarge: .protocolViolation("the response is too long")
        case .addressNotAllowed: .protocolViolation(Self.nearerAddress)
        case .disk(let code): .diskError(errno: code)
        }
    }
}

/// What the fetches of one job have in common: cookies, credentials, proxy, and speed limits. Made
/// by `DownloadEngine.makeFetchSession`.
package final class FetchSession: Sendable {
    fileprivate let requests: RequestFactory
    /// The address the job was added for.
    fileprivate let origin: URL?
    fileprivate let sessions: SessionMaker
    fileprivate let clock: EngineClock
    private let jitter: @Sendable () -> Double
    private let space: @Sendable (String) -> Int64?
    private let globalLimit: TokenBucket
    private let jobLimit: TokenBucket
    private let latestLimit: @Sendable () async -> Int64?
    private let didWait = OSAllocatedUnfairLock(initialState: false)

    init(request: JobRequest, environment: EngineEnvironment, clock: EngineClock, globalLimit: TokenBucket, speedLimit: Int64?,
         latestLimit: @escaping @Sendable () async -> Int64?) {
        self.latestLimit = latestLimit
        let setup = RequestSetup(request, environment: environment, settings: environment.settings())
        requests = setup.requests
        origin = setup.sources.first?.url
        sessions = setup.sessions
        jitter = environment.jitter
        space = environment.freeSpace
        self.clock = clock
        self.globalLimit = globalLimit
        jobLimit = TokenBucket(rate: speedLimit, now: clock.elapsed)
    }

    /// One TCP connection, used for one request at a time. Close it when done.
    ///
    /// `mayRedirect` is asked before a redirect is followed, with the address first asked for and the
    /// new one. What it refuses is not contacted.
    package func makeConnection(mayRedirect: @escaping @Sendable (_ from: URL, _ to: URL) -> Bool = { _, _ in true }) -> FetchConnection {
        FetchConnection(session: self, mayRedirect: mayRedirect)
    }

    /// Takes over the job's limit from the latest `DownloadEngine.setLimits`. Call it now and then
    /// while the session is in use. The global limit needs no such call.
    package func refreshSpeedLimit() async { jobLimit.setRate(await latestLimit()) }

    /// Whether a limit held anything back since the last call.
    package func takeLimiterWait() -> Bool {
        didWait.withLock { flag in
            defer { flag = false }
            return flag
        }
    }

    /// Back-off before the next try, with jitter; `attempt` counts from 1.
    package func backOff(attempt: Int) -> Duration { BackOff.delay(attempt: attempt, jitter: jitter()) }

    /// Free bytes for a folder; nil when unknown.
    package func freeSpace(_ directory: String) -> Int64? { space(directory) }

    package var elapsed: Duration { clock.elapsed() }
    package func sleep(_ duration: Duration) async throws { try await clock.sleep(duration) }

    fileprivate var isLimited: Bool { globalLimit.isLimited || jobLimit.isLimited }

    fileprivate func charge(_ count: Int) -> [(bucket: TokenBucket, ticket: TokenBucket.Ticket)] {
        [jobLimit, globalLimit].compactMap { bucket in bucket.charge(count).map { (bucket, $0) } }
    }

    fileprivate func noteWait() { didWait.withLock { $0 = true } }
}

/// One TCP connection of a `FetchSession`.
///
/// `@unchecked Sendable`: `current`, `check`, and `session` are touched only on `queue`, which is
/// serial; `control` has its own lock.
package final class FetchConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private enum Sink {
        case memory(Data)
        case file(descriptor: Int32, offset: Int64)
    }

    private struct Current {
        var task: URLSessionDataTask
        var range: Range<Int64>?
        var ifRange: String?
        var limit: Int64
        var sink: Sink
        var onBytes: @Sendable (Int) -> Void
        var redirects = 0
        var received: Int64 = 0
        var reply: FetchReply?
        var failure: FetchFailure?
        /// A chunked body on a connection that should stay open: its end can be verified.
        var isUnproven = false
        var continuation: CheckedContinuation<Result<(FetchReply, Data), FetchFailure>, Never>
    }

    private struct Check {
        var task: URLSessionDataTask
        var isReused = false
        var continuation: CheckedContinuation<Bool, Never>
    }

    private struct Control: Sendable {
        var isStopped = false
        var task: URLSessionTask?
        var nap: Task<Void, Never>?
    }

    private let shared: FetchSession
    private let mayRedirect: @Sendable (URL, URL) -> Bool
    private let queue = SessionMaker.delegateQueue()
    private var session: URLSession?
    private var current: Current?
    private var check: Check?
    private let control = OSAllocatedUnfairLock(initialState: Control())

    fileprivate init(session shared: FetchSession, mayRedirect: @escaping @Sendable (URL, URL) -> Bool) {
        self.shared = shared
        self.mayRedirect = mayRedirect
        super.init()
        session = shared.sessions.session(delegate: self, queue: queue, idleTimeout: shared.sessions.settings.readIdleTimeout)
    }

    /// The body in memory. Fails with `.tooLarge` when it has more than `limit` bytes.
    package func data(_ url: URL, range: Range<Int64>? = nil, limit: Int) async throws(FetchFailure) -> (reply: FetchReply, body: Data) {
        try await fetch(url, range: range, ifRange: nil, limit: Int64(limit), sink: .memory(Data())) { _ in }
    }

    /// Writes the body, or `range` of it, to `descriptor` from `offset` on. Nothing is written before
    /// the response has been checked; after a failure, some bytes may have been. `onBytes` is called
    /// on the connection's own queue after each write.
    package func write(_ url: URL, range: Range<Int64>? = nil, ifRange: String? = nil, limit: Int64 = .max, to descriptor: Int32,
                       at offset: Int64 = 0, onBytes: @escaping @Sendable (Int) -> Void = { _ in }) async throws(FetchFailure) -> FetchReply {
        try await fetch(url, range: range, ifRange: ifRange, limit: limit, sink: .file(descriptor: descriptor, offset: offset), onBytes).reply
    }

    /// Ends a request in progress as well. The connection is of no use afterwards.
    package func close() {
        stop()
        queue.addOperation { [self] in
            session?.finishTasksAndInvalidate()
            session = nil
        }
    }

    private func stop() {
        let (task, nap) = control.withLock { control in
            control.isStopped = true
            return (control.task, control.nap)
        }
        nap?.cancel()
        task?.cancel()
    }

    // MARK: Requests

    /// Returns only after the last write.
    private func fetch(_ address: URL, range: Range<Int64>?, ifRange: String?, limit: Int64, sink: Sink,
                       _ onBytes: @escaping @Sendable (Int) -> Void) async throws(FetchFailure) -> (reply: FetchReply, body: Data) {
        let (url, authorization) = address.separatingUserInfo()
        guard url.isWebURL else { throw .protocolViolation("an address that is not http or https") }
        guard shared.requests.mayFollow(from: shared.origin, to: url) else { throw .addressNotAllowed }
        if let range {
            guard !range.isEmpty, range.lowerBound >= 0 else { throw .protocolViolation("an empty range") }
            guard range.upperBound - range.lowerBound <= limit else { throw .tooLarge }
        }
        let result: Result<(FetchReply, Data), FetchFailure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.addOperation { [self] in
                    guard let session, !control.withLock({ $0.isStopped }) else { return continuation.resume(returning: .failure(.stopped)) }
                    var request = shared.requests.request(url, range: range, ifRange: ifRange)
                    if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
                    let task = session.dataTask(with: request)
                    current = Current(task: task, range: range, ifRange: ifRange, limit: limit, sink: sink, onBytes: onBytes,
                                      continuation: continuation)
                    launch(task)
                }
            }
        } onCancel: {
            stop()
        }
        let value = try result.get()
        return (value.0, value.1)
    }

    /// See `Connection.isStillOpen`: a chunked body that was cut off is reported as a success, but a
    /// connection that can be used again proves a proper ending.
    private func isStillOpen(_ url: URL, then continuation: CheckedContinuation<Bool, Never>) {
        guard let session, !control.withLock({ $0.isStopped }) else { return continuation.resume(returning: false) }
        let task = session.dataTask(with: shared.requests.request(url, range: 0..<1, ifRange: nil))
        check = Check(task: task, continuation: continuation)
        launch(task)
    }

    private func launch(_ task: URLSessionDataTask) {
        let isStopped = control.withLock { control in
            control.task = task
            return control.isStopped
        }
        task.resume()
        if isStopped { task.cancel() }
    }

    // MARK: URLSessionDataDelegate, on `queue`

    package func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard check?.task === task else { return }
        check?.isReused = metrics.transactionMetrics.first?.isReusedConnection ?? false
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let fetch = current, fetch.task === task else { return completionHandler(nil) }
        if let url = response.url { shared.requests.jar.store(response, from: url) }
        current?.redirects += 1
        guard current?.redirects ?? 0 <= SessionMaker.maximumRedirects else {
            current?.failure = .tooManyRedirects
            return completionHandler(nil)
        }
        guard let url = request.url, url.isWebURL else {
            current?.failure = .protocolViolation("redirect to an address that is not http or https")
            return completionHandler(nil)
        }
        guard let origin = task.originalRequest?.url, mayRedirect(origin, url), shared.requests.mayFollow(from: shared.origin, to: url),
              shared.requests.mayFollow(from: origin, to: url) else {
            current?.failure = .addressNotAllowed
            return completionHandler(nil)
        }
        completionHandler(shared.requests.request(url.separatingUserInfo().url, range: fetch.range, ifRange: fetch.ifRange))
    }

    package func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let fetch = current, fetch.task === dataTask, fetch.failure == nil else { return completionHandler(.cancel) }
        guard let response = response as? HTTPURLResponse else {
            current?.failure = .protocolViolation("not an HTTP response")
            return completionHandler(.cancel)
        }
        let url = response.url ?? dataTask.originalRequest?.url
        if let url { shared.requests.jar.store(response, from: url) }
        do throws(FetchFailure) {
            let total = try Self.validate(response, range: fetch.range, ifRange: fetch.ifRange, limit: fetch.limit)
            guard let url else { throw .protocolViolation("a response without an address") }
            current?.reply = FetchReply(url: url, bytes: 0, total: total,
                                        validator: Validators(etag: response.header("ETag"), lastModified: response.header("Last-Modified")).ifRange,
                                        contentType: response.header("Content-Type"))
            current?.isUnproven = fetch.range == nil && response.header("Transfer-Encoding") != nil
                && response.header("Connection")?.lowercased().contains("close") != true
            completionHandler(.allow)
        } catch {
            current?.failure = error
            completionHandler(.cancel)
        }
    }

    /// Everything that must hold before a byte of the body is used. Returns the size of the whole
    /// file for a range.
    static func validate(_ response: HTTPURLResponse, range: Range<Int64>?, ifRange: String?, limit: Int64) throws(FetchFailure) -> Int64? {
        let status = response.statusCode
        guard let range else {
            if status == 206 { throw .protocolViolation("206 without a range request") }
            guard status == 200 else { throw .http(status: status, retryAfter: RetryAfter.parse(response.header("Retry-After"))) }
            if !response.isEncoded, let length = response.contentLength, length > limit { throw .tooLarge }
            return nil
        }
        if status == 200 { throw ifRange == nil ? .protocolViolation("200 for a range request") : .resourceChanged }
        guard status == 206 else { throw .http(status: status, retryAfter: RetryAfter.parse(response.header("Retry-After"))) }
        if response.isEncoded { throw .protocolViolation("compressed range response") }
        guard let found = response.contentRange, let bounds = found.bounds else { throw .protocolViolation("206 without a valid Content-Range") }
        guard bounds.lowerBound == range.lowerBound, bounds.upperBound == range.upperBound - 1 else {
            throw .protocolViolation("Content-Range is \(bounds.lowerBound)-\(bounds.upperBound), not \(range.lowerBound)-\(range.upperBound - 1)")
        }
        if let length = response.contentLength, length != range.upperBound - range.lowerBound {
            throw .protocolViolation("Content-Length does not match Content-Range")
        }
        return found.total
    }

    package func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let fetch = current, fetch.task === dataTask, fetch.failure == nil else { return }
        let allowed = fetch.range.map { $0.upperBound - $0.lowerBound } ?? fetch.limit
        guard Int64(data.count) <= allowed - fetch.received else {
            return fail(fetch.range == nil ? .tooLarge : .protocolViolation("more bytes than the range has"))
        }
        // Small pieces under a limit keep the rate even.
        let step = shared.isLimited ? 64 * 1024 : 1024 * 1024
        var rest = data[...]
        while !rest.isEmpty {
            let part = rest.prefix(step)
            rest = rest.dropFirst(step)
            if let failure = take(part) { return fail(failure) }
            waitForLimit(part.count)
            if control.withLock({ $0.isStopped }) { return }
        }
    }

    private func take(_ bytes: Data) -> FetchFailure? {
        guard let fetch = current else { return .stopped }
        switch fetch.sink {
        case .memory(var body):
            // Not two references to the same bytes, or every append would copy them.
            current?.sink = .memory(Data())
            body.append(bytes)
            current?.sink = .memory(body)
        case .file(let descriptor, let offset):
            if let code = Self.write(bytes, to: descriptor, at: offset + fetch.received) { return .disk(errno: code) }
        }
        current?.received += Int64(bytes.count)
        fetch.onBytes(bytes.count)
        return nil
    }

    /// nil when everything was written, else `errno`.
    private static func write(_ bytes: Data, to descriptor: Int32, at offset: Int64) -> Int32? {
        bytes.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = pwrite(descriptor, buffer.baseAddress! + written, buffer.count - written, offset + Int64(written))
                if count > 0 { written += count } else if count == 0 { return EIO } else if errno != EINTR { return errno }
            }
            return nil
        }
    }

    private func fail(_ failure: FetchFailure) {
        current?.failure = failure
        current?.task.cancel()
    }

    /// Blocks `queue`, which stops the transport from reading more (spec/01 section 7).
    private func waitForLimit(_ count: Int) {
        let debts = shared.charge(count)
        guard !debts.isEmpty else { return }
        while !control.withLock({ $0.isStopped }) {
            let delay = debts.map { $0.bucket.delay(for: $0.ticket) }.max() ?? .zero
            guard delay > .zero else { return }
            shared.noteWait()
            // Short naps, so that a changed limit takes effect soon.
            let woke = DispatchSemaphore(value: 0)
            let nap = Task { [clock = shared.clock] in
                try? await clock.sleep(min(delay, .milliseconds(100)))
                woke.signal()
            }
            let isStopped = control.withLock { control in
                control.nap = nap
                return control.isStopped
            }
            if isStopped { nap.cancel() }
            woke.wait()
        }
    }

    package func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let answer = shared.sessions.answer(challenge)
        completionHandler(answer.0, answer.1)
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let answer = shared.sessions.answer(challenge)
        completionHandler(answer.0, answer.1)
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let check, check.task === task {
            self.check = nil
            return check.continuation.resume(returning: check.isReused)
        }
        guard let fetch = current, fetch.task === task else { return }
        current = nil
        let isStopped = control.withLock { control in
            control.task = nil
            return control.isStopped
        }
        func end(_ result: Result<(FetchReply, Data), FetchFailure>) { fetch.continuation.resume(returning: result) }

        if let failure = fetch.failure { return end(.failure(failure)) }
        if isStopped { return end(.failure(.stopped)) }
        if let error { return end(.failure(.transport(code: (error as? URLError)?.code.rawValue ?? URLError.unknown.rawValue))) }
        guard var reply = fetch.reply else { return end(.failure(.protocolViolation("no response"))) }
        if let range = fetch.range, fetch.received != range.upperBound - range.lowerBound { return end(.failure(.endedEarly)) }
        reply.bytes = fetch.received
        var body = Data()
        if case .memory(let data) = fetch.sink { body = data }
        guard fetch.isUnproven else { return end(.success((reply, body))) }
        Task { [reply, body, continuation = fetch.continuation] in
            let isWhole = await withCheckedContinuation { inner in
                queue.addOperation { self.isStillOpen(reply.url, then: inner) }
            }
            let isStopped = control.withLock { $0.isStopped }
            continuation.resume(returning: isWhole ? .success((reply, body)) : .failure(isStopped ? .stopped : .endedEarly))
        }
    }
}

/// How many connections to use: the adaptive controller and one host's limits (spec/01 section 6)
/// for callers that run their own pool. A pure value; times are passed in.
package struct FetchPace: Sendable {
    private var controller: AdaptiveController
    private var limit = HostLimit()
    private var meter = SpeedMeter()

    package init(policy: ConnectionPolicy, start: Int, now: Duration) {
        controller = AdaptiveController(policy: policy, start: start, now: now)
    }

    /// Connections to have open now.
    package func target(at now: Duration) -> Int { min(controller.target, max(1, limit.ceiling(at: now) ?? .max)) }
    /// No request before this.
    package var notBefore: Duration { limit.notBefore }
    /// Weighted average with a 3 s time constant.
    package var bytesPerSecond: Double { meter.bytesPerSecond }

    /// Call every 250 ms. `work` is what the controller tries to increase: bytes, or a value in
    /// proportion to finished pieces when they are small.
    package mutating func sample(bytes: Int64, work: Int64, over interval: Duration, limited: Bool, open: Int, now: Duration) {
        meter.add(bytes: bytes, over: interval)
        controller.sample(bytes: work, limited: limited, open: open, ceiling: limit.ceiling(at: now) ?? .max, now: now)
    }

    /// The server refused a request sent at `requestedAt`. Returns the new ceiling when this is not
    /// part of a refusal already counted.
    package mutating func refused(open: Int, working: Int, requestedAt: Duration, retryAfter: Duration?, backOff: (Int) -> Duration,
                                  now: Duration) -> Int? {
        guard let ceiling = limit.refuse(open: open, requestedAt: requestedAt, retryAfter: retryAfter, backOff: backOff, now: now) else { return nil }
        controller.refused(allowed: max(ceiling, working, 1), now: now)
        return ceiling
    }

    package mutating func delivered() { limit.delivered() }
}
