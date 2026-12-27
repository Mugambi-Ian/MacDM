import Foundation
import MacDMModels
import os

/// What a connection fetches next.
struct FetchPlan: Sendable {
    var entry: SegmentMap.EntryID
    var sourceIndex: Int
    var url: URL
    /// nil: the whole file, from a server without ranges.
    var range: Range<Int64>?
    var total: Int64?
    var validators: Validators
    var isPrimary: Bool
    /// The file is known not to be a web page.
    var excludesPages = false
}

enum FetchOutcome: Sendable {
    /// The segment is complete, or the server ended a response early but in good order.
    case finished
    /// The response ended without an error before its segment was complete.
    case endedEarly
    /// A stream of unknown length ended without an error. `isUnproven`: the transport would report
    /// the same if the server had broken off, so the connection has to be looked at.
    case streamEnded(isUnproven: Bool)
    case stopped
    case http(status: Int, retryAfter: Duration?)
    case resourceChanged
    /// A web page came instead of the file.
    case signInPage
    case protocolViolation(String)
    case tooManyRedirects
    case transport(code: Int, hadResponse: Bool, wasThrottled: Bool)
    case disk(errno: Int32)
}

/// One TCP connection: a `URLSession` of its own, fetching one segment at a time (spec/01 section 3).
///
/// `@unchecked Sendable`: `current` is touched only on `queue`, which is serial; `control` has its
/// own lock; shared job state is behind the job lock in `JobRunner`.
final class Connection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let id: SegmentMap.ConnectionID
    private unowned let runner: JobRunner
    private let requests: @Sendable () -> RequestFactory
    private let sessions: SessionMaker
    private let clock: EngineClock
    private let queue = SessionMaker.delegateQueue()
    private var session: URLSession?

    /// One request. Only on `queue`.
    private struct Current {
        var plan: FetchPlan
        var task: URLSessionDataTask
        var outcome: FetchOutcome?
        var redirects = 0
        var hasResponse = false
        var waitedForLimit = false
        /// The response covers bytes beyond the segment, so the end of the segment is not its end.
        var responseEnd: Int64?
        var received: Int64 = 0
        var promisesToStayOpen = false
        var continuation: CheckedContinuation<FetchOutcome, Never>
    }
    private var current: Current?

    /// The request of `isStillOpen`. Only on `queue`.
    private struct Check {
        var task: URLSessionDataTask
        var isReused = false
        var continuation: CheckedContinuation<Bool, Never>
    }
    private var check: Check?

    private struct Control: Sendable {
        var isStopped = false
        var task: URLSessionTask?
        var nap: Task<Void, Never>?
    }
    private let control = OSAllocatedUnfairLock(initialState: Control())

    init(id: SegmentMap.ConnectionID, runner: JobRunner, requests: @escaping @Sendable () -> RequestFactory,
         sessions: SessionMaker, clock: EngineClock) {
        self.id = id
        self.runner = runner
        self.requests = requests
        self.sessions = sessions
        self.clock = clock
        super.init()
        session = sessions.session(delegate: self, queue: queue, idleTimeout: sessions.settings.readIdleTimeout)
    }

    /// Returns only after the last write of this request.
    func fetch(_ plan: FetchPlan) async -> FetchOutcome {
        await withCheckedContinuation { continuation in
            queue.addOperation { [self] in
                guard let session, !control.withLock({ $0.isStopped }) else { return continuation.resume(returning: .stopped) }
                let task = session.dataTask(with: requests().request(plan.url, range: plan.range, ifRange: plan.validators.ifRange))
                current = Current(plan: plan, task: task, continuation: continuation)
                let isStopped = control.withLock { control in
                    control.task = task
                    return control.isStopped
                }
                task.resume()
                if isStopped { task.cancel() }
            }
        }
    }

    /// Whether the TCP connection survived the last response. `URLSession` reports a chunked body that
    /// was cut off as a success, but a connection that is still usable proves a proper ending.
    func isStillOpen(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.addOperation { [self] in
                guard let session, !control.withLock({ $0.isStopped }) else { return continuation.resume(returning: false) }
                let task = session.dataTask(with: requests().request(url, range: 0..<1, ifRange: nil))
                check = Check(task: task, continuation: continuation)
                let isStopped = control.withLock { control in
                    control.task = task
                    return control.isStopped
                }
                task.resume()
                if isStopped { task.cancel() }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard check?.task === task else { return }
        check?.isReused = metrics.transactionMetrics.first?.isReusedConnection ?? false
    }

    /// Ends the request in progress and any wait for the speed limit. The connection is of no use afterwards.
    func stop() {
        let (task, nap) = control.withLock { control in
            control.isStopped = true
            return (control.task, control.nap)
        }
        nap?.cancel()
        task?.cancel()
    }

    /// Call once, when no request is in progress. Lets the session release this object.
    func close() {
        queue.addOperation { [self] in
            session?.finishTasksAndInvalidate()
            session = nil
        }
    }

    // MARK: URLSessionDataDelegate, on `queue`

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard var fetch = current, fetch.outcome == nil else { return completionHandler(nil) }
        fetch.redirects += 1
        defer { current = fetch }
        guard fetch.redirects <= SessionMaker.maximumRedirects else {
            fetch.outcome = .tooManyRedirects
            return completionHandler(nil)
        }
        guard let url = request.url, url.isWebURL else {
            fetch.outcome = .protocolViolation("redirect to an address that is not http or https")
            return completionHandler(nil)
        }
        guard requests().mayFollow(from: task.originalRequest?.url, to: url) else {
            fetch.outcome = .protocolViolation(FetchFailure.nearerAddress)
            return completionHandler(nil)
        }
        completionHandler(requests().redirected(to: url, range: fetch.plan.range, ifRange: fetch.plan.validators.ifRange))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard current?.outcome == nil, let plan = current?.plan else { return completionHandler(.cancel) }
        current?.hasResponse = true
        guard let response = response as? HTTPURLResponse else {
            current?.outcome = .protocolViolation("not an HTTP response")
            return completionHandler(.cancel)
        }
        switch Self.validate(response, for: plan) {
        case .success(let end):
            current?.responseEnd = end
            // The transport shows a decoded chunked body as "Identity", so any value means chunked.
            current?.promisesToStayOpen = response.header("Transfer-Encoding") != nil
                && response.header("Connection")?.lowercased().contains("close") != true
            runner.responseAccepted(self, plan)
            completionHandler(.allow)
        case .failure(let refusal):
            current?.outcome = refusal.outcome
            completionHandler(.cancel)
        }
    }

    struct Refusal: Error {
        var outcome: FetchOutcome
        init(_ outcome: FetchOutcome) { self.outcome = outcome }
    }

    /// Everything that must hold before a byte of the body is written (spec/01 section 4.4). Returns
    /// the offset at which the response ends, if it says so.
    static func validate(_ response: HTTPURLResponse, for plan: FetchPlan) -> Result<Int64?, Refusal> {
        let status = response.statusCode
        func fail(_ outcome: FetchOutcome) -> Result<Int64?, Refusal> { .failure(Refusal(outcome)) }
        // Of another size than the file, or of a size nobody can compare.
        let isSignInPage = status == 200 && plan.excludesPages && WebPage.isPage(contentType: response.header("Content-Type"))
            && (plan.total == nil || response.isEncoded || response.contentLength != plan.total)
        if isSignInPage { return fail(.signInPage) }

        guard let range = plan.range else {
            guard status == 200 else {
                if status == 206 { return fail(.protocolViolation("206 without a range request")) }
                return fail(.http(status: status, retryAfter: RetryAfter.parse(response.header("Retry-After"))))
            }
            if let total = plan.total {
                if response.isEncoded { return fail(.protocolViolation("compressed response")) }
                if let length = response.contentLength, length != total { return fail(.resourceChanged) }
            }
            return .success(plan.total)
        }

        switch status {
        case 206: break
        case 200: return fail(.resourceChanged)
        case 416:
            // The range came from a known total, so the file must have become shorter.
            if let total = response.contentRange?.total, total != plan.total { return fail(.resourceChanged) }
            return fail(.protocolViolation("416 for a range inside the file"))
        default: return fail(.http(status: status, retryAfter: RetryAfter.parse(response.header("Retry-After"))))
        }
        if response.isEncoded { return fail(.protocolViolation("compressed range response")) }
        guard let found = response.contentRange, let bounds = found.bounds else {
            return fail(.protocolViolation("206 without a valid Content-Range"))
        }
        guard bounds.lowerBound == range.lowerBound else {
            return fail(.protocolViolation("Content-Range starts at \(bounds.lowerBound), not \(range.lowerBound)"))
        }
        guard let total = found.total else { return fail(.protocolViolation("Content-Range without a total")) }
        guard total == plan.total else { return fail(.resourceChanged) }
        if let length = response.contentLength, length != bounds.upperBound - bounds.lowerBound + 1 {
            return fail(.protocolViolation("Content-Length does not match Content-Range"))
        }
        // A server that ignores If-Range still gives itself away here.
        let validators = Validators(etag: response.header("ETag"), lastModified: response.header("Last-Modified"))
        if plan.validators.compare(validators) == .different { return fail(.resourceChanged) }
        return .success(bounds.upperBound + 1)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard current?.outcome == nil, let plan = current?.plan else { return }
        current?.received += Int64(data.count)
        (data as NSData).enumerateBytes { bytes, range, stop in
            var done = 0
            while done < range.length {
                // Small pieces under a limit keep the rate even; otherwise they only bound how long
                // a split has to wait for the write in progress.
                let size = min(range.length - done, runner.isLimited ? 64 * 1024 : 1024 * 1024)
                let result = runner.write(UnsafeRawBufferPointer(start: bytes + done, count: size), plan, connection: id)
                done += size
                if result.written > 0 { waitForLimit(result.written) }
                if let outcome = result.outcome {
                    finish(outcome)
                    stop.pointee = true
                    return
                }
            }
        }
    }

    /// Ends the current request with `outcome`, unless its response is just about to end by itself.
    private func finish(_ outcome: FetchOutcome) {
        guard let fetch = current else { return }
        current?.outcome = outcome
        if case .finished = outcome, let end = fetch.responseEnd, end == runner.end(of: fetch.plan) { return }
        if case .finished = outcome { runner.cutShort(fetch.plan) }
        fetch.task.cancel()
    }

    /// Blocks `queue`, which stops the transport from reading more (spec/01 section 7).
    private func waitForLimit(_ count: Int) {
        let debts = runner.charge(count)
        guard !debts.isEmpty else { return }
        while !control.withLock({ $0.isStopped }) {
            let delay = debts.map { $0.bucket.delay(for: $0.ticket) }.max() ?? .zero
            guard delay > .zero else { return }
            current?.waitedForLimit = true
            runner.didWaitForLimit()
            // Short naps, so that a changed limit takes effect soon.
            let woke = DispatchSemaphore(value: 0)
            let nap = Task { [clock] in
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
        let outcome: FetchOutcome
        if let known = fetch.outcome {
            outcome = known
        } else if isStopped {
            outcome = .stopped
        } else if let error {
            outcome = .transport(code: (error as? URLError)?.code.rawValue ?? URLError.unknown.rawValue,
                                 hadResponse: fetch.hasResponse, wasThrottled: fetch.waitedForLimit)
        } else if let range = fetch.plan.range, let end = fetch.responseEnd, fetch.received == end - range.lowerBound {
            // A server may answer with less than was asked for. The rest is asked for next.
            outcome = .finished
        } else {
            outcome = fetch.plan.total == nil ? .streamEnded(isUnproven: fetch.promisesToStayOpen) : .endedEarly
        }
        fetch.continuation.resume(returning: outcome)
    }
}
