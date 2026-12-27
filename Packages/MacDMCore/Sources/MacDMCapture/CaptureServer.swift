import Foundation
import MacDMModels
import Network
import os

/// The loopback HTTP API used by the browser extension (spec/07 sections 2 and 3).
///
/// Every request is checked in this order, and the first failure decides the answer: framing
/// (closed without a reply), Host and Origin (403), rate limits (429), token (401), route (404,
/// 405), content type (400), size (413), and only then is a body read.
public actor CaptureServer {
    static let readTimeout = Duration.seconds(5)
    static let maximumConnections = 64
    static let maximumBrowsers = 32
    /// Requests remembered so that they can be repeated or taken back.
    static let maximumRequests = 256
    /// Names the browser on every authenticated request; used for `lastSeen()` and nothing else.
    static let browserHeader = "X-MacDM-Browser"

    private let paths: AppPaths
    private let handler: any CaptureHandling
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Duration

    private var listener: LoopbackListener?
    /// Starts and stops run one after another, in the order they were asked for.
    private var lastChange: Task<Void, Never>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var limiter = RateLimiter()
    private var currentToken: CaptureToken?
    /// Changes with every new token.
    private var tokenGeneration = 0
    private var seen: [String: Date] = [:]
    private var requests: [UUID: RequestState] = [:]
    /// Oldest first.
    private var requestOrder: [UUID] = []
    private var failureStreams: [UUID: AsyncStream<Int>.Continuation] = [:]

    /// Never give it a request target, header, body, or URL: any of them may hold a secret.
    private static let log = Logger(subsystem: "local.macdm.app", category: "capture")

    public init(paths: AppPaths, handler: any CaptureHandling, clock: any Clock<Duration> = ContinuousClock()) {
        self.paths = paths
        self.handler = handler
        self.clock = clock
        now = Self.reading(of: clock)
    }

    // MARK: Listening

    /// Listens on loopback only and returns the port in use. Port 0 picks a free one. If the port is
    /// taken this throws and any listener already running stays up.
    @discardableResult
    public func start(port: Int) async throws -> Int {
        let previous = lastChange
        let change = Task { () async throws -> Int in
            await previous?.value
            return try await self.open(port)
        }
        lastChange = Task { _ = await change.result }
        return try await change.value
    }

    public func stop() async {
        let previous = lastChange
        let change = Task {
            await previous?.value
            await self.close()
        }
        lastChange = change
        await change.value
    }

    private func open(_ port: Int) async throws -> Int {
        // Without a token nothing could be authorised, so do not open the port at all.
        _ = try loadToken()
        if let listener, listener.port == port { return port }
        let opened = try await LoopbackListener.open(port: port) { [weak self] connection, port in
            guard let self else { return connection.cancel() }
            Task { await self.accept(connection, port: port) }
        } onFailure: { [weak self] port in
            Task { await self?.listenerFailed(port: port) }
        }
        let old = listener
        listener = opened
        await old?.close()
        Self.log.info("Listening on loopback port \(opened.port, privacy: .public)")
        return opened.port
    }

    private func close() async {
        let old = listener
        listener = nil
        await old?.close()
        for connection in connections.values { connection.forceCancel() }
    }

    /// Lets the next `start` open the same port again.
    func listenerFailed(port: Int) {
        guard listener?.port == port else { return }
        Self.log.error("The capture listener stopped working")
        // Its other socket may still be open and would hold the port.
        let old = listener
        listener = nil
        Task { await old?.close() }
        for stream in failureStreams.values { stream.yield(port) }
    }

    /// nil when not listening, also after a listener that had started stopped working.
    public func listeningPort() -> Int? { listener?.port }

    /// The port of each listener that stops working without having been asked to.
    public func listenerFailures() -> AsyncStream<Int> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
        failureStreams[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forgetFailureStream(id) } }
        return stream
    }

    private func forgetFailureStream(_ id: UUID) { failureStreams[id] = nil }

    // MARK: Token

    /// The pairing token, created on first use. Never log it.
    public func token() async throws -> String { try loadToken().value }

    /// The old token stops working at once.
    @discardableResult
    public func regenerateToken() async throws -> String {
        let token = try CaptureToken.create(at: paths.captureTokenFile)
        currentToken = token
        tokenGeneration += 1
        return token.value
    }

    private func loadToken() throws -> CaptureToken {
        if let currentToken { return currentToken }
        let token = try CaptureToken.loadOrCreate(at: paths.captureTokenFile)
        currentToken = token
        return token
    }

    // MARK: Browsers

    /// Last authenticated request per browser name.
    public func lastSeen() async -> [String: Date] { seen }

    private func recordSeen(_ browser: String) {
        seen[browser] = .now
        if seen.count > Self.maximumBrowsers, let oldest = seen.min(by: { $0.value < $1.value }) {
            seen[oldest.key] = nil
        }
    }

    // MARK: Connections

    var openConnections: Int { connections.count }

    private func accept(_ connection: NWConnection, port: Int) async {
        guard listener != nil, connections.count < Self.maximumConnections else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        defer { connections[id] = nil }
        connection.start(queue: .global(qos: .userInitiated))

        if let response = await response(on: connection, port: port) {
            Self.log.debug("Answered \(response.status, privacy: .public)")
            let timer = expire(connection)
            await connection.finish(with: response.serialised)
            // Closing with unread bytes would reset the connection and could destroy the answer.
            var drained = 0
            while drained < 1 << 20, let data = await connection.read() { drained += data.count }
            timer.cancel()
        }
        connection.cancel()
    }

    /// Cuts the connection when the read timeout has passed, however busy it looks.
    private func expire(_ connection: NWConnection) -> Task<Void, Never> {
        Task { [clock] in
            guard (try? await clock.sleep(for: Self.readTimeout)) != nil else { return }
            connection.forceCancel()
        }
    }

    /// nil: close without a word.
    private func response(on connection: NWConnection, port: Int) async -> HTTPResponse? {
        let timer = expire(connection)
        defer { timer.cancel() }

        var parser = HTTPRequestParser()
        while parser.head == nil {
            guard let data = await connection.read() else { return nil }
            parser.feed(data)
            if parser.hasFailed { return nil }
        }
        guard let head = parser.head else { return nil }
        guard case .passed(let origin) = RequestGate.check(head, port: port) else { return .error(403, "forbidden") }

        var response: HTTPResponse
        switch admit(head, origin: origin) {
        case .answer(let answer): response = answer
        case .route(let route, let generation):
            while !parser.isComplete {
                guard let data = await connection.read() else { return nil }
                parser.feed(data)
            }
            timer.cancel()
            // The token may have been replaced while the body was on its way.
            response = generation == tokenGeneration
                ? await perform(route, body: parser.body) : .error(401, "unauthorized")
        }
        response.origin = origin
        return response
    }

    // MARK: Admission

    private enum Admission {
        case answer(HTTPResponse)
        case route(Route, tokenGeneration: Int)
    }

    private func admit(_ head: HTTPRequestHead, origin: String?) -> Admission {
        guard limiter.admit(at: now()) else { return .answer(.error(429, "tooManyRequests")) }

        let allowed = Route.methods(for: head.target)
        if head.method == "OPTIONS" {
            guard origin != nil, head["access-control-request-method"] != nil else {
                return .answer(.error(403, "forbidden"))
            }
            guard !allowed.isEmpty else { return .answer(.error(404, "notFound")) }
            return .answer(HTTPResponse(status: 204, extraHeaders: [
                "Access-Control-Allow-Methods: \(allowed.joined(separator: ", "))",
                "Access-Control-Allow-Headers: Authorization, Content-Type, \(Self.browserHeader)",
                "Access-Control-Max-Age: 600",
            ]))
        }
        if head.target != Route.pingTarget {
            guard isAuthorised(head) else {
                if limiter.recordFailure(at: now()) {
                    Self.log.notice("Too many requests with a wrong token; refusing all requests for a minute")
                }
                return .answer(.error(401, "unauthorized"))
            }
            if let browser = head[Self.browserHeader.lowercased()].flatMap(JobsPayload.browserName) { recordSeen(browser) }
        }
        guard !allowed.isEmpty else { return .answer(.error(404, "notFound")) }
        guard let route = Route(method: head.method, target: head.target) else {
            guard !allowed.contains(head.method) else { return .answer(.error(400, "badQuery")) }
            var response = HTTPResponse.error(405, "methodNotAllowed")
            response.extraHeaders = ["Allow: \(allowed.joined(separator: ", "))"]
            return .answer(response)
        }
        if head.method == "POST" {
            // A page can post forms and plain text anywhere, but not this type.
            let type = head["content-type"]?.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
            guard type == "application/json" else { return .answer(.error(400, "contentType")) }
        }
        guard head.contentLength <= HTTPRequestParser.maximumBody else { return .answer(.error(413, "tooLarge")) }
        return .route(route, tokenGeneration: tokenGeneration)
    }

    private func isAuthorised(_ head: HTTPRequestHead) -> Bool {
        let scheme = "Bearer "
        guard let currentToken, let value = head["authorization"], value.hasPrefix(scheme) else { return false }
        return currentToken.matches(String(value.dropFirst(scheme.count)))
    }

    // MARK: Endpoints

    private func perform(_ route: Route, body: Data) async -> HTTPResponse {
        switch route {
        case .ping:
            return .json(200, Ping())
        case .status:
            let status = await handler.captureStatus()
            return .json(200, StatusReply(
                version: Self.version, running: status.running, queued: status.queued,
                bytesPerSecond: Int64(exactly: status.bytesPerSecond.rounded()) ?? 0))
        case .activeJobs:
            var jobs = Array(await handler.activeJobs(limit: Route.maximumRows).prefix(Route.maximumRows))
            // JSON has no infinity, and one odd number should not lose the list.
            for index in jobs.indices {
                if jobs[index].fraction?.isFinite == false { jobs[index].fraction = nil }
                if !jobs[index].bytesPerSecond.isFinite { jobs[index].bytesPerSecond = 0 }
            }
            return .json(200, ["jobs": jobs])
        case .captureSettings:
            let settings = await handler.captureSettings()
            return .json(200, SettingsReply(
                captureExtensions: settings.captureExtensions, captureMinimumSize: settings.captureMinimumSize,
                captureAllowedSites: settings.captureAllowedSites, captureBlockedSites: settings.captureBlockedSites))
        case .pause(let id):
            return await handler.pauseJob(id) ? .json(200, [String: String]()) : .error(404, "notFound")
        case .resume(let id):
            return await handler.resumeJob(id) ? .json(200, [String: String]()) : .error(404, "notFound")
        case .addJobs:
            return await addJobs(body)
        case .withdraw(let id):
            return .json(200, WithdrawReply(kept: await withdraw(id)))
        }
    }

    private func addJobs(_ body: Data) async -> HTTPResponse {
        let payload: JobsPayload
        do {
            payload = try JobsPayload(body)
        } catch .tooLarge {
            return .error(413, "tooLarge")
        } catch .streamingUnavailable {
            return .error(400, "streamingUnavailable")
        } catch {
            return .error(400, "malformed")
        }
        if let browser = payload.browser { recordSeen(browser) }
        if payload.confirm {
            await handler.confirm(payload.drafts)
            return .json(201, AddReply())
        }

        let reply: AddReply
        if let id = payload.requestID {
            switch requests[id] {
            // The browser took it back before it got here, and is downloading the file itself.
            case .withdrawn: return .error(409, "withdrawn")
            // The same request again: the same answer, and nothing added twice.
            case .submitted(let earlier): reply = await earlier.value
            case nil:
                let task = Task { [handler] in await Self.submit(payload.drafts, to: handler) }
                remember(.submitted(task), for: id)
                reply = await task.value
            }
        } else {
            reply = await Self.submit(payload.drafts, to: handler)
        }
        // The extension cancels the browser's own download on 201, so never say it for nothing.
        guard !reply.ids.isEmpty || !reply.duplicates.isEmpty || reply.completed != nil
        else { return .error(503, "notAccepted") }
        return .json(201, reply)
    }

    private static func submit(_ drafts: [JobDraft], to handler: any CaptureHandling) async -> AddReply {
        var reply = AddReply()
        for (index, outcome) in await handler.submit(drafts).enumerated() {
            switch outcome {
            case .added(let id): reply.ids.append(id)
            case .duplicate(let id): reply.duplicates.append(id)
            case .duplicateCompleted(let id): reply.completed = (reply.completed ?? []) + [id]
            case .rejected: reply.rejected = (reply.rejected ?? []) + [index]
            }
        }
        return reply
    }

    // MARK: Taking a request back

    private enum RequestState {
        case submitted(Task<AddReply, Never>)
        /// The value says whether MacDM kept the download.
        case withdrawn(Task<Bool, Never>)
    }

    /// The browser stopped waiting for the answer to this request. Returns whether MacDM keeps the
    /// download: exactly one of the two should have it. The request may still be on its way, being
    /// worked on, or long done.
    private func withdraw(_ id: UUID) async -> Bool {
        let submitted: Task<AddReply, Never>?
        switch requests[id] {
        case .withdrawn(let earlier): return await earlier.value
        case .submitted(let task): submitted = task
        case nil: submitted = nil
        }
        let task = Task { [handler] in
            guard let reply = await submitted?.value else { return false }
            // The file was already on its way here before this request.
            var kept = !reply.duplicates.isEmpty
            for job in reply.ids where await !handler.withdraw(job) { kept = true }
            return kept
        }
        remember(.withdrawn(task), for: id)
        return await task.value
    }

    private func remember(_ state: RequestState, for id: UUID) {
        if requests.updateValue(state, forKey: id) == nil { requestOrder.append(id) }
        if requestOrder.count > Self.maximumRequests { requests[requestOrder.removeFirst()] = nil }
    }

    private struct Ping: Encodable {
        var app = "MacDM"
        var api = 1
    }

    private struct StatusReply: Encodable {
        var version: String
        var running, queued: Int
        var bytesPerSecond: Int64
    }

    private struct SettingsReply: Encodable {
        var captureExtensions: [String]
        var captureMinimumSize: Int64
        var captureAllowedSites, captureBlockedSites: [String]
    }

    private struct AddReply: Encodable {
        var ids: [Job.ID] = []
        /// Jobs that were already downloading the same link.
        var duplicates: [Job.ID] = []
        /// Jobs that finished downloading the same link earlier. Nothing was added for them: the app
        /// asks the owner. Absent when there are none.
        var completed: [Job.ID]?
        /// Positions in the request of jobs the queue would not take. Absent when it took them all.
        var rejected: [Int]?
    }

    private struct WithdrawReply: Encodable {
        var kept: Bool
    }

    private static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"

    /// Time since now on `clock`, as a plain duration.
    private static func reading(of clock: some Clock<Duration>) -> @Sendable () -> Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }
}

public enum CaptureServerError: Error, Sendable, Equatable {
    case portInUse(Int)
    case listenerFailed(String)
    case tokenUnavailable
}

/// The endpoints of spec/07 section 2. Targets are compared as sent: nothing is decoded or
/// normalised, so `/v1/../v1/ping` and `/v1/%70ing` are simply unknown.
enum Route: Equatable {
    case ping, status, addJobs, activeJobs, captureSettings
    case pause(Job.ID), resume(Job.ID)
    /// The id the browser gave its `POST /v1/jobs`.
    case withdraw(UUID)

    static let pingTarget = "/v1/ping"
    static let maximumRows = 20

    init?(method: String, target: String) {
        switch (method, target) {
        case ("GET", Self.pingTarget): self = .ping
        case ("GET", "/v1/status"): self = .status
        case ("POST", "/v1/jobs"): self = .addJobs
        case ("GET", "/v1/jobs?state=active"): self = .activeJobs
        case ("GET", "/v1/settings/capture"): self = .captureSettings
        case ("POST", _):
            guard let action = Self.action(target) else { return nil }
            self = action
        default: return nil
        }
    }

    /// Empty when there is no such endpoint.
    static func methods(for target: String) -> [String] {
        switch target {
        case pingTarget, "/v1/status", "/v1/settings/capture", "/v1/jobs?state=active": ["GET"]
        case "/v1/jobs": ["GET", "POST"]
        default: action(target) == nil ? [] : ["POST"]
        }
    }

    private static func action(_ target: String) -> Route? {
        let parts = target.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0].isEmpty, parts[1] == "v1", parts[3].utf8.count == 36,
              let id = UUID(uuidString: String(parts[3])) else { return nil }
        switch (parts[2], parts[4]) {
        case ("jobs", "pause"): return .pause(id)
        case ("jobs", "resume"): return .resume(id)
        case ("requests", "withdraw"): return .withdraw(id)
        default: return nil
        }
    }
}
