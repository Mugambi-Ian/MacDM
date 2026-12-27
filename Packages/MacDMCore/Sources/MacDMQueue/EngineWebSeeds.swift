import Foundation
import MacDMEngine
import MacDMModels
import Network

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

/// Fetches blocklists with the download engine's rules, for `TorrentEnvironment.fetchBlocklist`.
public struct EngineBlocklists: Sendable {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) { self.engine = engine }

    /// All of it in memory. Throws when there is more than `limit`, or a `BlocklistError`.
    public func fetch(_ url: URL, limit: Int) async throws -> Data {
        let request = JobRequest(sources: [Source(url: url)], destinationDirectory: "", inlineSecrets: JobSecrets())
        let connection = await engine.makeFetchSession(request).makeConnection(mayRedirect: EngineWebSeeds.mayRedirect)
        defer { connection.close() }
        do { return try await connection.data(url, limit: limit).body } catch FetchFailure.tooLarge { throw BlocklistError.tooLarge }
    }
}

extension EngineSettings {
    /// For the engine that serves web seeds: while torrents use the proxy, no host is reached without it.
    public static func forTorrents(_ settings: Settings) -> EngineSettings {
        var result = EngineSettings(settings)
        if settings.torrentUseProxy { result.proxyBypass = [] }
        return result
    }
}

extension EngineEnvironment {
    /// For the engine that serves web seeds. While torrents use a SOCKS5 proxy, it is used here the same
    /// way as for trackers: with the owner's password, which `connectionProxyDictionary` cannot carry,
    /// and with names looked up by the proxy.
    public func forTorrents(_ current: @escaping @Sendable () -> Settings) -> EngineEnvironment {
        var result = self
        result.settings = { .forTorrents(current()) }
        result.sessionFactory = SessionFactory { [base = sessionFactory, secrets] configuration, delegate, queue in
            let settings = current()
            if settings.torrentUseProxy {
                TorrentProxyConfiguration.apply(settings, password: { try? secrets.get(.proxyPassword) }, to: configuration)
            }
            return base.makeSession(configuration, delegate, queue)
        }
        return result
    }
}

enum TorrentProxyConfiguration {
    static func apply(_ settings: Settings, password: () -> String?, to configuration: URLSessionConfiguration) {
        guard let parts = URLComponents(string: settings.proxy), let host = parts.host, !host.isEmpty,
              ["socks5", "socks", "socks5h"].contains(parts.scheme?.lowercased()),
              let port = UInt16(exactly: parts.port ?? 1_080).flatMap({ NWEndpoint.Port(rawValue: $0) })
        else { return }
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(host.trimmingCharacters(in: ["[", "]"])), port: port))
        proxy.allowFailover = false
        if let user = parts.user, !user.isEmpty { proxy.applyCredential(username: user, password: password() ?? "") }
        configuration.connectionProxyDictionary = nil
        configuration.proxyConfigurations = [proxy]
    }
}
