import Foundation
import MacDMFeeds
import MacDMModels

/// What a source can do, from `t=caps`.
public struct SourceCapabilities: Sendable, Equatable {
    /// The server's own name for itself, if it gave one.
    public var title: String?
    public var categoryCount: Int

    public init(title: String? = nil, categoryCount: Int = 0) {
        self.title = title
        self.categoryCount = categoryCount
    }
}

/// Reads Torznab replies. Everything in them is untrusted.
enum ResultParser {
    static let maximumBytes = 5 * 1024 * 1024
    static let maximumItems = 1_000
    static let maximumTitleLength = 300
    static let maximumCount = 1_000_000_000
    static let maximumSize: Int64 = 1 << 50
    private static let maximumAttributes = 200

    static var limits: SafeXML.Limits {
        var limits = SafeXML.Limits()
        limits.maxBytes = maximumBytes
        return limits
    }

    static func capabilities(_ data: Data) throws(SearchError) -> SourceCapabilities {
        let root = try document(data)
        try refuse(errorIn: root)
        guard root.name == "caps" else { throw .notASource }
        if let search = root.first("searching")?.first("search"),
           search.attribute("available")?.lowercased() == "no" {
            throw .searchUnavailable
        }
        let title = root.first("server")?.attribute("title").map { SearchText.line($0, limit: 80) }
        let categories = root.first("categories")?.children("category").prefix(10_000).count ?? 0
        return SourceCapabilities(title: title?.isEmpty == false ? title : nil, categoryCount: categories)
    }

    static func results(_ data: Data, baseURL: URL, source: SourceRef) throws(SearchError) -> [SearchResult] {
        let feed: SyndicationFeed
        do {
            feed = try SyndicationFeed.parse(data, baseURL: baseURL, limits: limits)
        } catch {
            if error == .tooLarge { throw .tooLarge }
            // A Torznab error reply is not a feed.
            if let root = try? SafeXML.parse(data, limits: limits) { try refuse(errorIn: root) }
            throw error == .notAFeed ? .notASource : .malformed
        }
        guard feed.format == .rss else { throw .notASource }
        return feed.entries.prefix(maximumItems).enumerated().compactMap { index, entry in
            result(entry, index: index, source: source, baseURL: baseURL)
        }
    }

    /// The code of a `<error code="…">` reply, if that is what the data is.
    static func errorCode(in data: Data) -> Int? {
        guard let root = try? SafeXML.parse(data, limits: limits), root.name == "error" else { return nil }
        return root.attribute("code").flatMap { Int($0) }
    }

    private static func document(_ data: Data) throws(SearchError) -> SafeXML.Element {
        do {
            return try SafeXML.parse(data, limits: limits)
        } catch {
            throw switch error {
            case .tooLarge: .tooLarge
            case .empty: .notASource
            default: .malformed
            }
        }
    }

    private static func refuse(errorIn root: SafeXML.Element) throws(SearchError) {
        guard root.name == "error" else { return }
        // The description is left alone: servers put the request, key included, into it.
        throw SearchError.server(replyCode: root.attribute("code").flatMap { Int($0) } ?? 900)
    }

    // MARK: Items

    private static func result(_ entry: SyndicationFeed.Entry, index: Int, source: SourceRef, baseURL: URL) -> SearchResult? {
        let item = entry.element
        var attributes: [String: [String]] = [:]
        for element in item.children.lazy.filter({ $0.name == "attr" }).prefix(maximumAttributes) {
            guard let name = element.attribute("name")?.lowercased(), name.utf8.count <= 64,
                  let value = element.attribute("value") else { continue }
            attributes[name, default: []].append(value)
        }
        func attribute(_ name: String) -> String? { attributes[name]?.first }
        func text(_ name: String) -> String? {
            item.first(name).map { String($0.textContent.prefix(MagnetLink.maximumBytes)) }
        }

        let magnetTexts = [attribute("magneturl")]
            + entry.enclosures.filter { $0.url.scheme?.lowercased() == "magnet" }.map { $0.url.absoluteString }
            + [text("magnetURI"), text("link"), text("guid")]
        let magnet = magnetTexts.lazy.compactMap { $0.flatMap(MagnetLink.parse) }.first

        let torrent = entry.enclosures.first { enclosure in
            let type = enclosure.type ?? ""
            // The list does not show where a file is, so a source may not point to the owner's own network.
            return (try? SourceAddress.checkDownload(enclosure.url)) != nil && !enclosure.url.isNearer(than: baseURL)
                && (type.isEmpty || type.contains("bittorrent") || enclosure.url.path().lowercased().hasSuffix(".torrent"))
        }.map { SearchTorrentLink(url: $0.url, sourceID: source.id) }

        guard magnet != nil || torrent != nil else { return nil }

        let hash = magnet?.infoHash ?? attribute("infohash").flatMap { MagnetLink.infoHash($0.trimmingCharacters(in: .whitespaces)) }
        let size = [text("size"), attribute("size")].lazy.compactMap { $0.flatMap(byteCount) }.first
            ?? entry.enclosures.lazy.filter { $0.url.scheme?.lowercased() != "magnet" }.compactMap(\.length).first
                .flatMap { $0 <= maximumSize ? $0 : nil }
        let seeders = attribute("seeders").flatMap(count)
        let leechers = attribute("leechers").flatMap(count)
            // "peers" counts seeders and leechers together.
            ?? attribute("peers").flatMap(count).map { max(0, $0 - (seeders ?? 0)) }
        let category = SearchText.line(text("category") ?? attribute("category") ?? "", limit: 60)
        let title = SearchText.line(entry.title, limit: maximumTitleLength)

        return SearchResult(
            id: hash ?? "\(source.id.uuidString)#\(index)", title: title.isEmpty ? "Untitled" : title,
            size: size, published: entry.published, seeders: seeders, leechers: leechers,
            category: category.isEmpty ? nil : category, infoHash: hash, magnet: magnet?.url, torrent: torrent,
            sources: [source])
    }

    private static func count(_ text: String) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { (0...maximumCount).contains($0) ? $0 : nil }
    }

    private static func byteCount(_ text: String) -> Int64? {
        Int64(text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 0 && $0 <= maximumSize ? $0 : nil }
    }
}
