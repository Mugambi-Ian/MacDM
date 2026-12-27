import Foundation
import MacDMModels
import MacDMTestSupport
import Network
import Synchronization
import Testing
@testable import MacDMFeeds

/// Behaves like the queue where it matters here: web addresses only, no address twice.
final class FakeQueue: DraftAccepting, Sendable {
    private struct State {
        var drafts: [JobDraft] = []
        var ids: [String: Job.ID] = [:]
        var rejection: JobError?
    }
    private let state = Mutex(State())
    /// Whether a queue with the torrent module is being played.
    private let acceptsMagnets: Bool

    init(acceptsMagnets: Bool = false) { self.acceptsMagnets = acceptsMagnets }

    var drafts: [JobDraft] { state.withLock { $0.drafts } }
    var urls: [String] { drafts.map(\.url.absoluteString) }
    func reject(with error: JobError?) { state.withLock { $0.rejection = error } }

    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        drafts.map { draft in
            state.withLock { state in
                state.drafts.append(draft)
                if let rejection = state.rejection { return .rejected(rejection) }
                guard draft.url.isWebURL || (acceptsMagnets && draft.url.scheme == "magnet") else {
                    return .rejected(JobError(code: "invalidURL", message: "Not a web address."))
                }
                if let existing = state.ids[draft.url.absoluteString] { return .duplicate(existing: existing) }
                let id = UUID()
                state.ids[draft.url.absoluteString] = id
                return .added(id)
            }
        }
    }
}

final class FakeConditions: SystemConditions, Sendable {
    private let network: AsyncStream<NetworkState>
    private let networkInput: AsyncStream<NetworkState>.Continuation
    private let system: AsyncStream<SystemEvent>
    private let systemInput: AsyncStream<SystemEvent>.Continuation

    init(_ initial: NetworkState = NetworkState()) {
        (network, networkInput) = AsyncStream.makeStream()
        (system, systemInput) = AsyncStream.makeStream()
        networkInput.yield(initial)
    }

    func send(_ state: NetworkState) { networkInput.yield(state) }
    func send(_ event: SystemEvent) { systemInput.yield(event) }
    func networkUpdates() -> AsyncStream<NetworkState> { network }
    func systemEvents() -> AsyncStream<SystemEvent> { system }
    func volumeAvailable(_ path: String) -> Bool { true }
    func freeSpace(_ path: String) -> Int64? { nil }
}

struct Harness {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    let directory: TemporaryDirectory
    let server: RangeServer
    let clock = ManualClock()
    let settings: MemorySettingsStore
    let queue: FakeQueue
    let system: FakeConditions
    let controller: FeedController
    /// Added to the wall clock, to play a Mac that was asleep or switched off.
    let skew: Skew

    final class Skew: Sendable {
        let seconds = Mutex<TimeInterval>(0)
    }

    static func start(queue: FakeQueue = FakeQueue(), network: NetworkState = NetworkState(),
                      jitter: Duration = .seconds(30)) async throws -> Harness {
        let directory = try TemporaryDirectory()
        try FileManager.default.createDirectory(at: directory.paths.defaultDownloadDirectory, withIntermediateDirectories: true)
        let server = try await RangeServer.start()
        return Harness(directory: directory, server: server, settings: MemorySettingsStore(Settings(paths: directory.paths)),
                       queue: queue, network: network, jitter: jitter)
    }

    private init(directory: TemporaryDirectory, server: RangeServer, settings: MemorySettingsStore, queue: FakeQueue,
                 network: NetworkState, jitter: Duration) {
        self.directory = directory
        self.server = server
        self.settings = settings
        self.queue = queue
        system = FakeConditions(network)
        skew = Skew()
        controller = Self.controller(directory: directory, settings: settings, queue: queue, system: system,
                                     clock: clock, skew: skew, jitter: jitter)
    }

    private static func controller(directory: TemporaryDirectory, settings: MemorySettingsStore, queue: FakeQueue,
                                   system: FakeConditions, clock: ManualClock, skew: Skew,
                                   jitter: Duration) -> FeedController {
        let environment = FeedEnvironment(
            paths: directory.paths, settings: settings, queue: queue, system: system, clock: clock,
            now: { epoch.addingTimeInterval(TimeInterval(clock.now.offset.components.seconds) + skew.seconds.withLock { $0 }) })
        var options = FeedController.Options()
        options.fetcher.configuration = {
            let configuration = URLSessionConfiguration.ephemeral
            LoopbackGuard.install(in: configuration)
            RemoteStandIn.install(in: configuration)
            return configuration
        }
        options.jitter = { jitter }
        return FeedController(environment: environment, options: options)
    }

    /// A second controller on the same data: MacDM after a relaunch.
    func relaunched() -> (FeedController, FakeQueue) {
        let queue = FakeQueue()
        return (Self.controller(directory: directory, settings: settings, queue: queue, system: FakeConditions(),
                                clock: clock, skew: skew, jitter: .seconds(30)), queue)
    }

    // MARK: Serving

    func write(_ text: String, to name: String = "feed.xml") throws {
        try Data(text.utf8).write(to: server.staticDirectory.appending(path: name))
    }

    func unpublish(_ name: String = "feed.xml") throws {
        try FileManager.default.removeItem(at: server.staticDirectory.appending(path: name))
    }

    func url(_ name: String = "feed.xml", _ options: [String: String] = [:]) -> URL {
        server.staticURL(name, options)
    }

    func requests(_ name: String = "feed.xml") throws -> [RangeServer.Request] {
        try server.requests().filter { $0.path == "/static/\(name)" }
    }

    /// Publishes `text` and adds a feed for it.
    @discardableResult
    func add(_ text: String, name: String = "feed.xml", downloadExisting: Int? = nil,
             _ configure: (inout Feed) -> Void = { _ in }) async throws -> Feed.ID {
        try write(text, to: name)
        var feed = Feed(url: url(name), autoDownload: true)
        configure(&feed)
        try await controller.add(feed, downloadExisting: downloadExisting)
        return feed.id
    }

    func feed(_ id: Feed.ID) async throws -> Feed {
        try #require(await settings.settings.feeds.first { $0.id == id })
    }

    func states(_ id: Feed.ID) async -> [String: ItemState] {
        Dictionary(uniqueKeysWithValues: await controller.items(id).map { ($0.id, $0.state) })
    }

    // MARK: Time

    func startScheduler() async {
        await controller.start()
        await settle()
    }

    /// Waits until no check is running or due. Fetches are real, so this takes real moments.
    func settle() async {
        let limit = ContinuousClock.now.advanced(by: .seconds(20))
        var quiet = 0
        while quiet < 50, ContinuousClock.now < limit {
            let ready = await controller.isSettled
            let known = await controller.knowsNetwork
            quiet = ready && known ? quiet + 1 : 0
            await Task.yield()
        }
        #expect(quiet >= 50, "the controller did not settle")
    }

    func advance(minutes: Int) async {
        for _ in 0..<minutes {
            await clock.advance(by: .seconds(60))
            await settle()
        }
    }
}

extension ItemState {
    var isQueued: Bool { if case .queued = self { true } else { false } }
}

/// A loopback server whose replies the test writes, for what `rangeserver` cannot do.
final class ScriptedServer: Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
        /// Kept back until the test calls `release()`.
        var held = false
    }

    private let listener: NWListener
    private let log: Log
    let port: UInt16

    final class Log: Sendable {
        let requests = Mutex<[String]>([])
        let held = Mutex<[@Sendable () -> Void]>([])
    }

    var heldCount: Int { log.held.withLock { $0.count } }

    /// Sends every reply being held.
    func release() {
        let waiting = log.held.withLock { held in
            defer { held = [] }
            return held
        }
        for send in waiting { send() }
    }

    var requests: [String] { log.requests.withLock { $0 } }
    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private init(listener: NWListener, log: Log, port: UInt16) {
        self.listener = listener
        self.log = log
        self.port = port
    }

    deinit { listener.cancel() }

    static func start(_ reply: @escaping @Sendable (_ path: String) -> Reply) async throws -> ScriptedServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let log = Log()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                log.requests.withLock { $0.append(request) }
                let words = request.split(separator: " ")
                let answer = reply(words.count > 1 ? String(words[1]) : "/")
                var head = "HTTP/1.1 \(answer.status) X\r\nConnection: close\r\nContent-Length: \(answer.body.utf8.count)\r\n"
                for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
                let reply = Data((head + "\r\n" + answer.body).utf8)
                let send: @Sendable () -> Void = {
                    connection.send(content: reply, isComplete: true,
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
                if answer.held { log.held.withLock { $0.append(send) } } else { send() }
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: listener?.port?.rawValue ?? 0)
                case .failed(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return ScriptedServer(listener: listener, log: log, port: port)
    }
}
