import Foundation
import MacDMEngine
import MacDMModels

/// Web seeds of torrents, fetched with the download engine's rules: proxy, user agent, redirects,
/// certificates, and the checks of every range (spec/13 section 20.1).
///
/// Give it an engine of its own, with the same environment as the main one, and never call `setLimits`
/// on that one: the torrent client charges what it fetches here to its own limits, and the queue sets
/// the main engine to almost nothing while only torrents are running.
public struct EngineWebSeeds: WebSeedFetching {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) { self.engine = engine }

    public func makeConnection() -> any WebSeedConnection { Connection(engine: engine) }

    /// A web seed is chosen by a stranger. The torrent client judges the address in the torrent, and this
    /// keeps the server there from sending MacDM on to something nearer than itself: from the internet
    /// to the owner's network, or from there to this Mac.
    static func mayRedirect(from origin: URL, to target: URL) -> Bool { !target.isNearer(than: origin) }

    private actor Connection: WebSeedConnection {
        private let engine: DownloadEngine
        private var connection: FetchConnection?
        private var isClosed = false

        init(engine: DownloadEngine) { self.engine = engine }

        func fetch(_ url: URL, range: Range<Int64>) async throws(WebSeedFailure) -> WebSeedReply {
            guard !isClosed, !Task.isCancelled else { throw .stopped }
            if connection == nil {
                // No job's cookies or credentials: a torrent's maker chose this address.
                let request = JobRequest(sources: [Source(url: url)], destinationDirectory: "", inlineSecrets: JobSecrets())
                let made = await engine.makeFetchSession(request).makeConnection(mayRedirect: EngineWebSeeds.mayRedirect)
                guard !isClosed else {
                    made.close()
                    throw .stopped
                }
                connection = made
            }
            guard let connection else { throw .stopped }
            do {
                let (reply, body) = try await connection.data(url, range: range, limit: range.count)
                return WebSeedReply(data: body, total: reply.total, url: reply.url)
            } catch {
                throw Self.failure(error)
            }
        }

        nonisolated func close() { Task { await self.end() } }

        private func end() {
            isClosed = true
            connection?.close()
            connection = nil
        }

        private static func failure(_ failure: FetchFailure) -> WebSeedFailure {
            switch failure.verdict {
            case .stop: return .stopped
            case .refused(let retryAfter): return .busy(retryAfter: retryAfter)
            case .offline: return .temporary("There is no network.")
            default: break
            }
            return switch failure {
            case .endedEarly, .transport: failure.verdict == .retry ? .temporary("The connection was lost.") : .unusable("The server cannot be used.")
            case .http(let status, _): failure.verdict == .retry ? .temporary("The server answers with error \(status).") : .unusable("The server answers with error \(status).")
            case .protocolViolation: .unusable("The server does not send the parts asked for.")
            case .tooManyRedirects: .unusable("The server redirects too often.")
            default: .unusable("The server cannot be used.")
            }
        }
    }
}
