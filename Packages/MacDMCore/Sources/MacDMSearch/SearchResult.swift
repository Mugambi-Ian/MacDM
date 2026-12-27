import Foundation
import MacDMModels

/// Where a result's `.torrent` file is. The address often holds the source's API key, so it is not
/// public and does not show when the value is printed or inspected.
public struct SearchTorrentLink: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let url: URL
    /// The source that gave the address.
    public let sourceID: UUID

    public var description: String { "torrent file" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["sourceID": sourceID]) }
}

/// One row of search results. Every string is bounded and safe to show.
public struct SearchResult: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var size: Int64?
    public var published: Date?
    public var seeders: Int?
    public var leechers: Int?
    public var category: String?
    /// 40 lowercase hex characters (version 1), or 64 for a version 2 only magnet link.
    public var infoHash: String?
    public var magnet: URL?
    public var torrent: SearchTorrentLink?
    /// Every source that listed it.
    public var sources: [SourceRef]

    public init(id: String, title: String, size: Int64? = nil, published: Date? = nil, seeders: Int? = nil,
                leechers: Int? = nil, category: String? = nil, infoHash: String? = nil, magnet: URL? = nil,
                torrent: SearchTorrentLink? = nil, sources: [SourceRef] = []) {
        self.id = id
        self.title = title
        self.size = size
        self.published = published
        self.seeders = seeders
        self.leechers = leechers
        self.category = category
        self.infoHash = infoHash
        self.magnet = magnet
        self.torrent = torrent
        self.sources = sources
    }
}

public enum SearchResults {
    /// Rows past this number, after merging, are dropped.
    public static let maximum = 5_000

    /// Merges results with the same info-hash: the one with the most seeders is kept, gaps are filled
    /// from the others, and every source is listed. Returned with the most seeders first.
    public static func merge(_ results: [SearchResult]) -> [SearchResult] {
        var merged: [SearchResult] = []
        var positions: [String: Int] = [:]
        for result in results {
            guard let hash = result.infoHash else {
                merged.append(result)
                continue
            }
            guard let position = positions[hash] else {
                positions[hash] = merged.count
                merged.append(result)
                continue
            }
            let old = merged[position]
            let newIsBetter = (result.seeders ?? -1) > (old.seeders ?? -1)
            var best = newIsBetter ? result : old
            let other = newIsBetter ? old : result
            best.size = best.size ?? other.size
            best.published = best.published ?? other.published
            best.leechers = best.leechers ?? other.leechers
            best.category = best.category ?? other.category
            best.magnet = best.magnet ?? other.magnet
            best.torrent = best.torrent ?? other.torrent
            best.sources = old.sources + result.sources.filter { source in !old.sources.contains { $0.id == source.id } }
            merged[position] = best
        }
        merged.sort { a, b in
            let (x, y) = (a.seeders ?? -1, b.seeders ?? -1)
            if x != y { return x > y }
            if a.title != b.title { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            return a.id < b.id
        }
        return Array(merged.prefix(maximum))
    }
}
