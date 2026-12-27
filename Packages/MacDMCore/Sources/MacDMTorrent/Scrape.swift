import Foundation

/// What a tracker says about a torrent without an announce (BEP 48).
struct ScrapeResponse: Sendable, Equatable {
    struct Counts: Sendable, Equatable {
        var seeds: Int?
        var leechers: Int?
        /// Complete downloads so far.
        var completed: Int?
    }

    /// Torrents the tracker does not know are missing, or have only zeros.
    var torrents: [Digest20: Counts]
    /// Seconds.
    var minimumInterval: Int64?

    /// A hybrid torrent has a swarm for each of its hashes. Peers that know both are in both, so the
    /// counts are not added up: the larger one is nearer to the truth.
    var combined: Counts? {
        guard let first = torrents.values.first else { return nil }
        func larger(_ a: Int?, _ b: Int?) -> Int? { a.map { max($0, b ?? 0) } ?? b }
        return torrents.values.dropFirst().reduce(first) {
            Counts(seeds: larger($0.seeds, $1.seeds), leechers: larger($0.leechers, $1.leechers), completed: larger($0.completed, $1.completed))
        }
    }
}

enum Scrape {
    /// Asked for in one request.
    static let maximumHashes = 8

    /// The scrape address of an HTTP tracker, by the convention BEP 48 describes. nil: it has none.
    static func address(for announce: String) -> String? {
        guard let scheme = announce.range(of: "://"), let slash = announce.lastIndex(of: "/"), slash >= scheme.upperBound else { return nil }
        let name = announce.index(after: slash)
        guard announce[name...].hasPrefix("announce") else { return nil }
        return announce[..<name] + "scrape" + announce[name...].dropFirst("announce".count)
    }

    /// Whether the tracker can be asked at all. Every UDP tracker can.
    static func isPossible(_ announce: String) -> Bool { announce.lowercased().hasPrefix("udp:") || address(for: announce) != nil }

    static func parse(_ body: Data, _ hashes: [Digest20]) throws -> Result<ScrapeResponse, TrackerError> {
        let value = try BencodeDecoder.decode(body, limit: HTTPTracker.responseLimit)
        guard value.dictionaryValue != nil else { throw BencodeError.notADictionary }
        if let reason = value["failure reason"]?.bytesValue {
            return .failure(TrackerError(fromTracker: String(decoding: reason, as: UTF8.self)))
        }
        guard let files = value["files"]?.dictionaryValue else { throw BencodeError.notADictionary }
        var torrents: [Digest20: ScrapeResponse.Counts] = [:]
        for hash in hashes {
            guard let entry = files[hash.bytes] else { continue }
            func count(_ key: String) -> Int? { entry[key]?.integerValue.flatMap { $0 >= 0 ? Int($0) : nil } }
            torrents[hash] = .init(seeds: count("complete"), leechers: count("incomplete"), completed: count("downloaded"))
        }
        return .success(ScrapeResponse(torrents: torrents, minimumInterval: value["flags"]?["min_request_interval"]?.integerValue))
    }
}

extension UDPTracker {
    static func scrapePacket(_ hashes: [Digest20], _ connection: Data, _ transaction: UInt32) -> Data {
        var packet = connection
        packet.append(bigEndian: 2)
        packet.append(bigEndian: Int(transaction))
        for hash in hashes { packet.append(hash.bytes) }
        return packet
    }

    /// Seeds, completed, leechers for each hash, in the order asked.
    static func parseScrape(_ packet: Data, _ hashes: [Digest20]) throws(TrackerError) -> ScrapeResponse {
        let body = try body(packet, action: 2, minimum: 8 + hashes.count * 12)
        var torrents: [Digest20: ScrapeResponse.Counts] = [:]
        for (index, hash) in hashes.enumerated() {
            let start = index * 12
            torrents[hash] = .init(seeds: body.bigEndian(at: start), leechers: body.bigEndian(at: start + 8), completed: body.bigEndian(at: start + 4))
        }
        return ScrapeResponse(torrents: torrents)
    }
}
