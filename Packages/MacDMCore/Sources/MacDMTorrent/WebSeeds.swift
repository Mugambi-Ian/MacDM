import Foundation
import MacDMModels

/// One HTTP server that has the whole torrent (BEP 19). Only its session touches it.
final class WebSeed {
    static let maximumConnections = 4
    static let longestPause = Duration.seconds(10 * 60)
    static let longestAskedPause = Duration.seconds(60 * 60)

    /// Negative, so that it is never the number of a peer.
    let id: SourceID
    let base: String
    let host: String
    /// Pieces it sent wrong.
    var strikes = 0
    /// Failed requests since the last good one.
    var failures = 0
    var problem: String?
    /// Not used any more in this session.
    var isDropped = false
    var notBefore = Duration.zero
    var maximum = WebSeed.maximumConnections
    /// It has sent something: worth more than one connection.
    var isProven = false
    var workers: [Int: Task<Void, Never>] = [:]
    var meter = RateMeter()
    var downloaded: Int64 = 0

    init(id: SourceID, base: String) {
        self.id = id
        self.base = base
        host = URLComponents(string: base)?.host?.lowercased() ?? "?"
    }

    var row: TorrentProgress.WebSeedRow {
        let status: TorrentProgress.WebSeedRow.Status = if isDropped { .dropped(problem ?? "") }
            else if let problem { .waiting(problem) }
            else { workers.isEmpty ? .idle : .downloading }
        return .init(host: host, status: status, connections: workers.count, bytesPerSecond: meter.bytesPerSecond, downloadedBytes: downloaded)
    }
}

/// The web seeds of a session.
struct WebSeeds {
    /// nil: none, or nothing to fetch with.
    var addresses: WebSeedAddresses?
    var list: [WebSeed] = []
    var nextWorker = 0
}

// Web seeds supply blocks to the same picker as peers. Each connection takes one whole piece at a time
// and fetches it in ranges.
extension TorrentSession {
    private static let chunk = 1024 * 1024
    /// Small steps keep the rate even.
    private static let limitedChunk = 64 * 1024

    func startWebSeeds() async {
        guard let content, !content.isFinished, services.webSeeds != nil, webSeeds.list.isEmpty else { return }
        let metainfo = content.metainfo
        let bases = Metainfo.cleanWebSeeds(metainfo.webSeeds + (job.torrent?.webSeeds ?? []))
            .filter { services.allowsWebSeed(URLComponents(string: $0)?.host ?? "") && !schedule.isRefused(webSeed: $0) }
        guard !bases.isEmpty else { return }
        let addresses = await HashQueue.run { WebSeedAddresses(metainfo) }
        guard !hasStopped, webSeeds.list.isEmpty, let addresses else { return }
        webSeeds.addresses = addresses
        webSeeds.list = bases.enumerated().map { WebSeed(id: -1 - $0.offset, base: $0.element) }
    }

    /// Four times a second.
    func maintainWebSeeds(_ now: Duration) {
        guard !webSeeds.list.isEmpty else { return }
        for seed in webSeeds.list { seed.meter.update(now: now) }
        guard phase == .downloading, let content else { return }
        self.content?.picker.webSeeds = webSeeds.list.count { !$0.isDropped }
        guard content.picker.hasUnassigned else { return }
        for seed in webSeeds.list {
            while isUsable(seed), seed.workers.count < (seed.isProven ? seed.maximum : 1) {
                webSeeds.nextWorker += 1
                let worker = webSeeds.nextWorker
                seed.workers[worker] = Task { await self.work(seed, worker) }
            }
        }
    }

    func stopWebSeeds() {
        for seed in webSeeds.list {
            for task in seed.workers.values { task.cancel() }
            seed.workers = [:]
        }
    }

    private func isUsable(_ seed: WebSeed) -> Bool { !seed.isDropped && now >= seed.notBefore }

    /// One connection, for as long as there are pieces for it.
    private func work(_ seed: WebSeed, _ worker: Int) async {
        guard let fetcher = services.webSeeds, let addresses = webSeeds.addresses else { return }
        let connection = fetcher.makeConnection()
        defer {
            connection.close()
            seed.workers[worker] = nil
        }
        let started = epoch
        func isCurrent() -> Bool { !Task.isCancelled && phase == .downloading && epoch == started && !seed.isDropped }

        while isCurrent(), isUsable(seed), seed.workers.count <= seed.maximum, let blocks = withinWriteCache({ $0.claimPiece(for: seed.id) }), !blocks.isEmpty {
            var open = blocks
            var failure: WebSeedFailure?
            while failure == nil, isCurrent() {
                // Others may have sent some of them, or the owner may not want the file any more.
                open = open.filter { content?.picker.isAwaited($0, from: seed.id) == true }
                let isLimited = limits.download.contains { ($0 as? TokenBucket)?.isLimited ?? true }
                let part = Self.run(open, limit: isLimited ? Self.limitedChunk : Self.chunk)
                guard let first = part.first, let geometry = content?.geometry else { break }
                let length = part.reduce(0) { $0 + $1.length }
                let delay = SessionLimits.delay(limits.download, length)
                if delay > .zero { try? await services.time.sleep(delay) }
                guard isCurrent() else { break }
                let offset = geometry.offset(of: first.piece) + Int64(first.offset)
                switch await fetch(geometry, offset, length, addresses, seed, connection) {
                case .failure(let error): failure = error
                case .success(let data):
                    guard isCurrent() else { break }
                    seed.failures = 0
                    seed.problem = nil
                    seed.isProven = true
                    seed.downloaded += Int64(length)
                    seed.meter.add(length)
                    downloadMeter.add(length)
                    services.statistics.downloaded(length)
                    sessionDownloaded += Int64(length)
                    var position = data.startIndex
                    for block in part {
                        // A copy, so that a block does not keep the whole range in memory.
                        accept(block, Data(data[position..<(position + block.length)]), from: seed.id)
                        position += block.length
                    }
                    open.removeFirst(part.count)
                }
            }
            guard epoch == started, content != nil else { return }
            for block in open { _ = content?.picker.reject(block, of: seed.id) }
            if let failure { failed(seed, failure) }
        }
    }

    /// The first blocks that follow each other without a gap.
    private static func run(_ blocks: [BlockRequest], limit: Int) -> [BlockRequest] {
        var result: [BlockRequest] = []
        var length = 0
        for block in blocks {
            if let last = result.last { guard last.offset + last.length == block.offset, length + block.length <= limit else { break } }
            result.append(block)
            length += block.length
        }
        return result
    }

    private func fetch(_ geometry: PieceGeometry, _ offset: Int64, _ length: Int, _ addresses: WebSeedAddresses, _ seed: WebSeed,
                       _ connection: any WebSeedConnection) async -> Result<Data, WebSeedFailure> {
        var data = Data(capacity: length)
        for span in geometry.spans(offset: offset, length: length) {
            let file = geometry.files[span.file]
            guard !file.isPadding else {
                data.append(Data(count: span.length))
                continue
            }
            guard let url = addresses.url(seed.base, file: span.file) else { return .failure(.unusable("Its address cannot be used.")) }
            do {
                let reply = try await connection.fetch(url, range: span.fileOffset..<(span.fileOffset + Int64(span.length)))
                guard services.allowsWebSeed(reply.url.host() ?? "") else { return .failure(.unusable("It redirects to a place that is not allowed.")) }
                guard reply.data.count == span.length, reply.total == nil || reply.total == file.length else {
                    return .failure(.unusable("Its file has another size."))
                }
                data.append(reply.data)
            } catch {
                return .failure(error)
            }
        }
        return .success(data)
    }

    private func failed(_ seed: WebSeed, _ failure: WebSeedFailure) {
        guard !seed.isDropped else { return }
        var asked: Duration?
        switch failure {
        case .stopped: return
        case .unusable(let message): return drop(seed, message)
        case .busy(let retryAfter):
            // The connections that work go on; this one was too many.
            let others = seed.workers.count - 1
            seed.maximum = max(1, min(seed.maximum, others))
            guard others == 0 else { return }
            asked = retryAfter.map { min($0, WebSeed.longestAskedPause) }
            seed.problem = "The server is busy."
        case .temporary(let message): seed.problem = message
        }
        // Several connections often fail together, which counts once.
        guard now >= seed.notBefore else { return }
        seed.failures += 1
        let pause = min(.seconds(1 << min(seed.failures - 1, 10)), WebSeed.longestPause) * Double.random(in: 0.8...1.2)
        seed.notBefore = now + max(pause, asked ?? .zero)
    }

    private func drop(_ seed: WebSeed, _ reason: String) {
        seed.isDropped = true
        seed.problem = reason
        for task in seed.workers.values { task.cancel() }
        content?.picker.webSeeds = webSeeds.list.count { !$0.isDropped }
        content?.picker.releaseAll(of: seed.id)
        for peer in peers.values { requestMore(peer) }
    }

    func strikeWebSeed(_ id: SourceID) {
        guard let seed = webSeeds.list.first(where: { $0.id == id }), !seed.isDropped else { return }
        seed.strikes += 1
        if seed.strikes >= Self.maximumStrikes { drop(seed, "It sent wrong data.") }
    }
}
