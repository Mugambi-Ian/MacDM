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
    static func mayRedirect(from origin: URL, to target: URL) -> Bool { distance(target) >= distance(origin) }

    /// 0: this Mac. 1: the local network. 2: anywhere else. A name is not looked up, except the ones
    /// that always mean this Mac or the local network.
    private static func distance(_ url: URL) -> Int {
        var host = (url.host(percentEncoded: false) ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") { return 0 }
        if host.hasSuffix(".local") { return 1 }
        // `127.1` and `2130706433` are this Mac too. A leading zero means octal to some and nothing to
        // the resolver of macOS, so the nearer of the two readings counts.
        var four = in_addr()
        let readings = [inet_aton(host, &four) == 1 ? withUnsafeBytes(of: &four) { Array($0) } : nil,
                        IPv4Address(host).map { Array($0.rawValue) }]
        if let nearest = readings.compactMap({ $0.map(distance) }).min() { return nearest }
        var six = in6_addr()
        guard inet_pton(AF_INET6, host, &six) == 1 else { return 2 }
        let bytes = withUnsafeBytes(of: &six) { Array($0) }
        // IPv4 in IPv6: mapped, translated (NAT64), or in the old compatible form, which `::` and `::1` have too.
        if bytes[0..<10].allSatisfy({ $0 == 0 }), [[0, 0], [0xFF, 0xFF]].contains(Array(bytes[10..<12])) {
            return bytes[0..<15].allSatisfy { $0 == 0 } ? 0 : distance(Array(bytes[12...]))
        }
        if bytes[0..<12].elementsEqual([0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) { return distance(Array(bytes[12...])) }
        return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) ? 1 : 2
    }

    private static func distance(_ four: [UInt8]) -> Int {
        switch (four[0], four[1]) {
        case (0, _), (127, _): 0
        case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): 1
        default: 2
        }
    }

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
