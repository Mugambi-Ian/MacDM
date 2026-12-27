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
    func forget() { known = [:] }

    /// Throws `EngineError`, `Offline`, or `CancellationError`.
    func fetch(_ url: URL, limit: Int) async throws -> ManifestDocument {
        var attempt = 0
        while true {
            attempt += 1
            // A new one each time: a cancelled or broken connection cannot be used again.
            let connection = session.makeConnection()
            defer { connection.close() }
            let failure: FetchFailure
            do throws(FetchFailure) {
                let (reply, body) = try await connection.data(url, limit: limit)
                return ManifestDocument(url: reply.url, data: body)
            } catch { failure = error }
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
