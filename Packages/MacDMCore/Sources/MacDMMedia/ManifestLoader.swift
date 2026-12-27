import Foundation
import MacDMEngine
import MacDMModels

/// Fetches playlists and keys through the job's session. Every address is fetched once.
actor ManifestLoader: ManifestLoading {
    static let maximumAttempts = 5

    private let session: FetchSession
    /// False for the Add sheet, where the owner is waiting: network errors are reported at once.
    private let retriesNetworkErrors: Bool
    private var known: [URL: Task<ManifestDocument, any Error>] = [:]
    private var knownFacts: [URL: FileFacts?] = [:]

    init(session: FetchSession, retriesNetworkErrors: Bool) {
        self.session = session
        self.retriesNetworkErrors = retriesNetworkErrors
    }

    func load(_ url: URL) async throws -> ManifestDocument {
        let task = known[url] ?? Task { try await self.fetch(url, limit: MediaLimits.manifestBytes) }
        known[url] = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The next load asks the server again.
    func forget() {
        known = [:]
        knownFacts = [:]
    }

    func facts(about url: URL) async throws -> FileFacts? {
        if let known = knownFacts[url] { return known }
        let reply = try await request(url, range: 0..<1, limit: 1)?.reply
        let facts = reply.flatMap { reply in reply.total.map { FileFacts(size: $0, validator: reply.validator) } }
        knownFacts[url] = .some(facts)
        return facts
    }

    /// Throws `EngineError`, `Offline`, or `CancellationError`.
    func fetch(_ url: URL, limit: Int) async throws -> ManifestDocument {
        guard let (reply, body) = try await request(url, range: nil, limit: limit) else { throw EngineError.manifestInvalid("it cannot be read") }
        return ManifestDocument(url: reply.url, data: body)
    }

    /// nil only for a range that the server does not serve.
    private func request(_ url: URL, range: Range<Int64>?, limit: Int) async throws -> (reply: FetchReply, body: Data)? {
        var attempt = 0
        while true {
            attempt += 1
            // A new one each time: a cancelled or broken connection cannot be used again.
            let connection = session.makeConnection()
            defer { connection.close() }
            let failure: FetchFailure
            do throws(FetchFailure) {
                return try await connection.data(url, range: range, limit: limit)
            } catch { failure = error }
            if range != nil {
                switch failure {
                case .protocolViolation, .http(status: 416, _): return nil
                default: break
                }
            }
            var wait = session.backOff(attempt: attempt)
            switch failure.verdict {
            case .stop: throw CancellationError()
            case .refused(let retryAfter): wait = retryAfter ?? wait
            case .retry:
                if case .transport = failure, !retriesNetworkErrors { throw failure.engineError(for: url) }
            case .offline:
                guard retriesNetworkErrors else { throw failure.engineError(for: url) }
                if attempt >= Self.maximumAttempts { throw Offline() }
            case .expired, .fatal, .disk: throw failure.engineError(for: url)
            }
            guard attempt < Self.maximumAttempts else { throw failure.engineError(for: url) }
            try await session.sleep(wait)
        }
    }

    /// The queue starts the job again when the network is back.
    struct Offline: Error {}
}
