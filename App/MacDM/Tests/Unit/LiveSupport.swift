import AppKit
import CryptoKit
import Foundation
import MacDMEngine
import MacDMModels
import MacDMQueue
import MacDMStore
import MacDMTestSupport
import Network
import Synchronization
import Testing
@testable import MacDM

/// A machine with a network, plenty of room, and nothing happening.
struct QuietConditions: SystemConditions {
    func networkUpdates() -> AsyncStream<NetworkState> { AsyncStream { $0.yield(NetworkState()) } }
    func systemEvents() -> AsyncStream<SystemEvent> { AsyncStream { _ in } }
    func volumeAvailable(_ path: String) -> Bool { true }
    func freeSpace(_ path: String) -> Int64? { 1_000_000_000_000 }
}

/// `SystemActions` with a Trash inside the test's own directory.
final class TestActions: SystemActions {
    let trash: URL
    private let files = Mutex<[URL]>([])
    var finished: [URL] { files.withLock { $0 } }

    init(trash: URL) { self.trash = trash }

    func open(_ file: URL) async {}
    func reveal(_ files: [URL]) async {}
    func moveToTrash(_ item: URL) async throws {
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: item, to: trash.appending(path: item.lastPathComponent))
    }
    func downloadFinished(_ file: URL) async { files.withLock { $0.append(file) } }
    func sleep() async throws {}
    func shutDown() async throws {}
    func quit() async {}
}

/// The app's model on the real queue, engine, stores and post-processor, inside one temporary
/// directory. `launch()` may be called again after `quit()`, which is what a relaunch is.
@MainActor
final class LiveApp {
    let temporary: TemporaryDirectory
    let actions: TestActions
    let system = FakeSystem()
    private let guardLog = LoopbackGuard.Log()
    private(set) var model: AppModel!
    private(set) var stack: CoreStack!
    /// Set before `launch()`, to move the queue's and the feeds' time by hand.
    var time = StackTime()
    private(set) var hub: CaptureHub!

    var paths: AppPaths { temporary.paths }
    var blocked: [String] { guardLog.violations }

    init() throws {
        temporary = try TemporaryDirectory()
        actions = TestActions(trash: temporary.url.appending(path: "trash", directoryHint: .isDirectory))
    }

    func launch() async {
        let prompts = OwnerPrompts()
        let stack = CoreStack(
            paths: paths, secrets: FileSecretStore(paths: paths), actions: actions, prompts: prompts,
            conditions: QuietConditions(), feedConditions: QuietConditions(),
            sessionFactory: SessionFactory { [guardLog] configuration, delegate, queue in
                LoopbackGuard.install(in: configuration, log: guardLog)
                return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
            },
            time: time, trackerSession: { [guardLog] in LoopbackGuard.install(in: $0, log: guardLog) })
        self.stack = stack
        model = AppModel(
            services: AppServices(queue: LiveQueue(stack: stack), settings: stack.settings, stack: stack, prompts: prompts,
                                  initialSettings: Settings(paths: paths)),
            defaults: nil, system: system)
        await model.start()
    }

    /// The capture server, on a free port, and the feeds.
    func startServices() async throws -> TestBrowser {
        // Never the usual port: an installed MacDM may be listening on it.
        model.updateSettings { $0.captureAPIPort = 0 }
        let hub = CaptureHub(bringForward: {})
        hub.modelDidStart(model)
        self.hub = hub
        await model.startServices(hub: hub)
        let control = try #require(model.live?.control)
        return TestBrowser(port: try #require(await control.status().port), token: try await control.token())
    }

    func quit() async {
        await model.shutDown()
        model = nil
        stack = nil
    }

    // MARK: Looking

    /// The one job there is.
    func only() throws -> Job.ID {
        #expect(model.boxes.count == 1)
        return try #require(model.boxes.keys.first)
    }

    func job(_ id: Job.ID) -> Job? { model.boxes[id]?.row.job }
    func status(_ id: Job.ID) -> JobStatus? { job(id)?.status }

    /// The jobs as they are on the disk.
    func savedJobs() throws -> [Job] {
        struct Document: Decodable { var jobs: [Job] }
        return try MacDMJSON.decoder().decode(Document.self, from: Data(contentsOf: paths.jobsFile)).jobs
    }

    func path(_ url: URL) -> String { url.path(percentEncoded: false) }

    func partFiles(in folder: URL? = nil) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path(folder ?? paths.defaultDownloadDirectory))) ?? []
        return names.filter { $0.hasSuffix(FileName.partSuffix) }
    }

    func add(_ draft: JobDraft) async throws -> Job.ID {
        try #require(await model.queue.submit([draft]).first?.addedID)
    }

    func wait(_ seconds: Double = 300, sourceLocation: SourceLocation = #_sourceLocation,
              until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in \(seconds) s. Jobs: \(model.boxes.values.map { ($0.row.job.status, $0.row.job.lastError?.code ?? "-") })",
                     sourceLocation: sourceLocation)
    }

    func waitFor(_ status: JobStatus, _ id: Job.ID, sourceLocation: SourceLocation = #_sourceLocation) async {
        await wait(sourceLocation: sourceLocation) { self.status(id) == status }
    }
}

/// The extension's side of the capture server.
struct TestBrowser {
    let port: Int
    let token: String
    var name = "Chrome"

    struct Answer {
        var status: Int
        var body: [String: Any]
        func ids(_ key: String) -> [Job.ID] { (body[key] as? [String] ?? []).compactMap(UUID.init(uuidString:)) }
    }

    @discardableResult
    func send(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Answer {
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/\(path)")))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(name, forHTTPHeaderField: "X-MacDM-Browser")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return Answer(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: object ?? [:])
    }

    func capture(_ url: URL, request: UUID? = nil, confirm: Bool = false, _ more: [String: Any] = [:]) async throws -> Answer {
        var body: [String: Any] = ["jobs": [more.merging(["url": url.absoluteString]) { first, _ in first }],
                                   "confirm": confirm, "browser": name]
        if let request { body["request"] = request.uuidString }
        return try await send("POST", "jobs", body)
    }
}

func sha256(_ path: String) throws -> String {
    let handle = try FileHandle(forReadingFrom: URL(filePath: path))
    defer { try? handle.close() }
    var hasher = SHA256()
    while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty { hasher.update(data: data) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Body bytes sent for a server's requests, without the engine's one-byte probes.
func fetchedBytes(_ requests: some Sequence<RangeServer.Request>) -> Int64 {
    requests.reduce(0) { total, request in
        guard request.range != "bytes=0-0", let first = request.first, let last = request.last else { return total }
        return total + last - first + 1
    }
}

/// What is still missing may be asked for more than once, when it is shared out again among the
/// connections; how often depends on the speed.
func expectNothingSavedIsAskedForAgain(_ requests: some Sequence<RangeServer.Request>, _ state: ResumeState,
                                       sourceLocation: SourceLocation = #_sourceLocation) {
    for request in requests where request.range != "bytes=0-0" {
        guard let first = request.first, let last = request.last else { continue }
        #expect(!state.segments.contains { $0.received > 0 && first < $0.cursor && last >= $0.start },
                "\(first)-\(last)", sourceLocation: sourceLocation)
    }
}

/// A loopback HTTP proxy that insists on a password and answers every request itself with `body`.
final class TestProxy: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let counts: Counts

    final class Counts: Sendable {
        let values = Mutex<(refused: Int, served: Int)>((0, 0))
    }

    var refused: Int { counts.values.withLock { $0.refused } }
    var served: Int { counts.values.withLock { $0.served } }

    init(user: String, password: String, body: Data) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let counts = Counts()
        self.counts = counts
        let queue = DispatchQueue(label: "macdm.test-proxy")
        let expected = "proxy-authorization: basic " + Data("\(user):\(password)".utf8).base64EncodedString().lowercased()
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.serve(connection, expected: expected, body: body, counts: counts)
        }
        let (states, state) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { state.yield($0) }
        listener.start(queue: queue)
        for await value in states {
            if case .ready = value { break }
            if case .failed(let error) = value { throw error }
        }
        port = try #require(listener.port?.rawValue)
    }

    deinit { listener.cancel() }

    private static func serve(_ connection: NWConnection, expected: String, body: Data, counts: Counts, received: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            var received = received
            if let data { received.append(data) }
            guard let end = received.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil || received.count > 65_536 { connection.cancel() } else {
                    serve(connection, expected: expected, body: body, counts: counts, received: received)
                }
                return
            }
            let head = String(decoding: received[..<end.lowerBound], as: UTF8.self).lowercased()
            var reply: Data
            if head.contains(expected) {
                counts.values.withLock { $0.served += 1 }
                reply = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n".utf8)
                reply.append(body)
            } else {
                counts.values.withLock { $0.refused += 1 }
                reply = Data("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"test\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            connection.send(content: reply, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
