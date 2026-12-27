import Foundation
import MacDMModels

/// The state of a search, sent each time a source answers or fails.
public struct SearchReport: Sendable, Equatable {
    /// Merged, with the most seeders first.
    public var results: [SearchResult]
    public var failures: [SourceFailure]
    /// Sources still to answer.
    public var pending: Int

    public var isComplete: Bool { pending == 0 }

    public init(results: [SearchResult] = [], failures: [SourceFailure] = [], pending: Int = 0) {
        self.results = results
        self.failures = failures
        self.pending = pending
    }
}

/// What "Download" on a result gives.
public enum TorrentPayload: Sendable, Equatable {
    case magnet(URL)
    /// The bytes of a `.torrent` file.
    case file(Data)
}

/// Searches the sources the owner added, and nothing else (spec/13 section 18). Queries are not
/// logged and not kept.
public actor SearchClient {
    public static let timeout = Duration.seconds(15)
    public static let maximumQueryLength = 500
    public static let maximumTorrentBytes = 10 * 1024 * 1024

    private let secrets: any SecretStoring
    private let clock: any Clock<Duration>
    private let fetcher: SourceFetcher
    private var current: Task<Void, Never>?

    public init(secrets: any SecretStoring, clock: any Clock<Duration> = ContinuousClock(),
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) {
        self.secrets = secrets
        self.clock = clock
        fetcher = SourceFetcher(configuration: configuration)
    }

    /// The query as it would be sent. Empty: nothing is sent.
    public static func normalise(_ query: String) -> String {
        SearchText.line(query, limit: maximumQueryLength)
    }

    /// The "Test" button: `t=caps`. `apiKey` is a key that has not been saved yet; nil uses the
    /// stored one, and an empty string sends none.
    public func test(_ source: SearchSource, apiKey: String? = nil,
                     network: SearchNetwork = SearchNetwork()) async throws(SearchError) -> SourceCapabilities {
        let key = if let apiKey { apiKey } else { try Self.storedKey(source.id, in: secrets) }
        let data = try await request(source, parameters: [("t", "caps")], key: key, network: network)
        return try ResultParser.capabilities(data)
    }

    /// Searches every enabled source at once. A new search, or `cancel()`, ends the previous one: its
    /// stream finishes without a complete report. With no query or no enabled source the only report
    /// is empty and nothing is sent.
    public func search(_ query: String, sources: [SearchSource],
                       network: SearchNetwork = SearchNetwork()) -> AsyncStream<SearchReport> {
        current?.cancel()
        current = nil
        let query = Self.normalise(query)
        var seen = Set<UUID>()
        let enabled = sources.filter { $0.enabled && seen.insert($0.id).inserted }
        let (stream, continuation) = AsyncStream.makeStream(of: SearchReport.self, bufferingPolicy: .bufferingNewest(1))
        guard !query.isEmpty, !enabled.isEmpty else {
            continuation.yield(SearchReport())
            continuation.finish()
            return stream
        }
        let task = Task {
            await run(query, sources: enabled, network: network, into: continuation)
            continuation.finish()
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        current = task
        return stream
    }

    public func cancel() {
        current?.cancel()
        current = nil
    }

    private func run(_ query: String, sources: [SearchSource], network: SearchNetwork,
                     into continuation: AsyncStream<SearchReport>.Continuation) async {
        await withTaskGroup(of: (Int, Result<[SearchResult], SearchError>).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask { (index, await self.results(query, from: source, network: network)) }
            }
            // Kept by the source's place in the list, so that the order of answers changes nothing.
            var found: [Int: [SearchResult]] = [:]
            var failures: [Int: SourceFailure] = [:]
            var pending = sources.count
            for await (index, result) in group {
                if Task.isCancelled { return }
                pending -= 1
                switch result {
                case .success(let results): found[index] = results
                case .failure(let error): failures[index] = SourceFailure(source: SourceRef(sources[index]), error: error)
                }
                continuation.yield(SearchReport(
                    results: SearchResults.merge(found.keys.sorted().flatMap { found[$0] ?? [] }),
                    failures: failures.keys.sorted().compactMap { failures[$0] }, pending: pending))
            }
        }
    }

    private func results(_ query: String, from source: SearchSource,
                         network: SearchNetwork) async -> Result<[SearchResult], SearchError> {
        do throws(SearchError) {
            let key = try Self.storedKey(source.id, in: secrets)
            let data = try await request(source, parameters: [("t", "search"), ("q", query)], key: key, network: network)
            return .success(try await Self.parse(data, source: source))
        } catch {
            return .failure(error)
        }
    }

    /// Off the actor, so that large replies are read side by side.
    @concurrent
    private static func parse(_ data: Data, source: SearchSource) async throws(SearchError) -> [SearchResult] {
        try ResultParser.results(data, baseURL: source.baseURL, source: SourceRef(source))
    }

    private static func storedKey(_ id: UUID, in secrets: any SecretStoring) throws(SearchError) -> String {
        do {
            return try secrets.get(.searchAPIKey(sourceID: id)) ?? ""
        } catch {
            throw .keyUnavailable
        }
    }

    /// One request to a source's own address, the only place its key is added.
    private func request(_ source: SearchSource, parameters: [(String, String)], key: String,
                         network: SearchNetwork) async throws(SearchError) -> Data {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try SourceAddress.request(source.baseURL, parameters: key.isEmpty ? parameters : parameters + [("apikey", key)])
        let reply = try await fetcher.fetch(url, limit: ResultParser.maximumBytes, network: network,
                                            allowsMagnet: false, timeout: Self.timeout, clock: clock)
        guard case .body(let data, let status) = reply else { throw .redirectRefused }
        guard status == 200 else { throw Self.failure(status: status, body: data) }
        return data
    }

    private static func failure(status: Int, body: Data) -> SearchError {
        if let code = ResultParser.errorCode(in: body) { return .server(replyCode: code) }
        return switch status {
        case 401, 403: .keyRejected
        case 429: .limitReached
        default: .httpStatus(status)
        }
    }

    /// The magnet link, or the `.torrent` file fetched here so that an address holding the key never
    /// reaches the download list.
    public func payload(for result: SearchResult, network: SearchNetwork = SearchNetwork()) async throws(SearchError) -> TorrentPayload {
        if let magnet = result.magnet { return .magnet(magnet) }
        guard let link = result.torrent else { throw .notATorrent }
        try SourceAddress.checkDownload(link.url)
        // A key in the address must not cross the internet in the clear.
        if link.url.query()?.lowercased().contains("apikey=") == true { try SourceAddress.check(link.url) }
        let reply = try await fetcher.fetch(link.url, limit: Self.maximumTorrentBytes, network: network,
                                            allowsMagnet: true, timeout: Self.timeout, clock: clock)
        switch reply {
        case .magnet(let text):
            guard let magnet = MagnetLink.parse(text) else { throw .notATorrent }
            return .magnet(magnet.url)
        case .body(let data, let status):
            guard status == 200 else { throw Self.failure(status: status, body: data) }
            // A torrent file is a bencoded dictionary.
            guard data.first == UInt8(ascii: "d"), data.last == UInt8(ascii: "e") else { throw .notATorrent }
            return .file(data)
        }
    }
}
