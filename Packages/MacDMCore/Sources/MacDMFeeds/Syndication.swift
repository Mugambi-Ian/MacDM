import Foundation
import MacDMModels

/// An RSS 2.0, Atom 1.0, or RSS 1.0 document: what each item says, with the whole element tree kept
/// so that a caller can read extension elements in any namespace (Torznab's `attr`, for example).
public struct SyndicationFeed: Sendable, Equatable {
    public enum Format: Sendable, Equatable { case rss, atom, rdf }

    public struct Entry: Sendable, Equatable {
        /// `guid`, Atom `id`, or `rdf:about`.
        public var guid: String?
        public var title: String
        /// The item's web page.
        public var link: URL?
        public var published: Date?
        /// `http`, `https`, and `magnet` only, resolved against `xml:base` or the feed's address.
        public var enclosures: [Enclosure]
        public var element: SafeXML.Element

        /// The id of spec/10: `guid`, else the first enclosure's address, else the link.
        public var identifier: String? { guid ?? enclosures.first?.url.absoluteString ?? link?.absoluteString }
    }

    public var format: Format
    public var title: String
    public var entries: [Entry]
    public var root: SafeXML.Element

    /// Items past this number are ignored.
    public static let maximumEntries = 5_000
    static let maximumEnclosures = 8
    static let maximumTitleLength = 1_000
    static let maximumAddressBytes = 8 * 1024
    public static let torrentType = "application/x-bittorrent"

    public static func parse(_ data: Data, baseURL: URL, limits: SafeXML.Limits = SafeXML.Limits()) throws(FeedError) -> SyndicationFeed {
        let root: SafeXML.Element
        do {
            root = try SafeXML.parse(data, baseURL: baseURL, limits: limits)
        } catch {
            throw switch error {
            case .tooLarge: .tooLarge
            case .empty: .notAFeed
            case .entities: .malformed("it declares XML entities")
            case .tooDeep: .malformed("it is nested too deeply")
            case .tooManyElements: .malformed("it has too many elements")
            case .malformed: looksLikeHTML(data) ? .notAFeed : .malformed("it is not well-formed XML")
            }
        }
        typealias NS = SafeXML.Namespace
        let format: Format
        let channel: SafeXML.Element
        var items: [SafeXML.Element]
        switch (root.name.lowercased(), root.namespace) {
        case ("rss", _):
            format = .rss
            channel = root.first("channel") ?? root
            items = channel.children("item")
            if channel != root { items += root.children("item") }
        case ("feed", NS.atom), ("feed", NS.none), ("feed", "http://purl.org/atom/ns#"):
            format = .atom
            channel = root
            items = root.children("entry", namespace: root.namespace)
        case ("rdf", NS.rdf):
            format = .rdf
            channel = root.first("channel", namespace: NS.rss1) ?? root.first("channel") ?? root
            items = root.children("item", namespace: NS.rss1) + root.children("item")
        default:
            throw .notAFeed
        }
        let namespace = format == .atom ? root.namespace : format == .rdf ? NS.rss1 : NS.none
        let title = text(of: channel.first("title", namespace: namespace) ?? channel.first("title"))
        return SyndicationFeed(format: format, title: title,
                               entries: items.prefix(maximumEntries).map { entry($0, format: format, namespace: namespace) },
                               root: root)
    }

    private static func looksLikeHTML(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return head.contains("<!doctype html") || head.contains("<html")
    }

    // MARK: Items

    private static func entry(_ item: SafeXML.Element, format: Format, namespace: String) -> Entry {
        typealias NS = SafeXML.Namespace
        func child(_ name: String) -> SafeXML.Element? {
            item.first(name, namespace: namespace) ?? item.first(name)
        }
        func value(_ element: SafeXML.Element?) -> String? {
            guard let trimmed = element?.textContent.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }

        var guid: String?
        var link: URL?
        var dateText: String?
        var rawLinks: [String] = []
        switch format {
        case .rss, .rdf:
            guid = format == .rdf ? item.attribute("about", namespace: NS.rdf) : value(child("guid"))
            if let raw = value(child("link")) {
                rawLinks.append(raw)
                link = webAddress(raw, base: child("link")?.baseURL)
            }
            dateText = value(child("pubDate")) ?? value(item.first("date", namespace: NS.dublinCore))
        case .atom:
            guid = value(child("id"))
            let links = item.children("link", namespace: namespace)
            let page = links.first { ($0.attribute("rel") ?? "alternate") == "alternate" }
            if let page, let raw = page.attribute("href") {
                link = webAddress(raw, base: page.baseURL)
            }
            rawLinks = links.compactMap { $0.attribute("href") }
            dateText = value(child("published")) ?? value(child("updated")) ?? value(child("issued")) ?? value(child("modified"))
        }
        let enclosures = enclosures(of: item, format: format, namespace: namespace, links: rawLinks)
        return Entry(guid: guid?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty, title: text(of: child("title")),
                     link: link, published: dateText.flatMap(FeedDate.parse), enclosures: enclosures, element: item)
    }

    private struct Found {
        var enclosure: Enclosure
        var isImage: Bool
    }

    private static func enclosures(of item: SafeXML.Element, format: Format, namespace: String, links: [String]) -> [Enclosure] {
        typealias NS = SafeXML.Namespace
        var found: [Found] = []
        var seen = Set<String>()

        func add(_ raw: String?, element: SafeXML.Element, length: String?, type: String?, image: Bool = false) {
            guard let raw, let url = downloadAddress(raw, base: element.baseURL), seen.insert(url.absoluteString).inserted
            else { return }
            let size = length.flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 > 0 ? $0 : nil }
            let mime = type?.trimmingCharacters(in: .whitespaces).lowercased().nonEmpty.map { String($0.prefix(128)) }
            found.append(Found(enclosure: Enclosure(url: url, length: size, type: mime),
                               isImage: image || mime?.hasPrefix("image/") == true))
        }
        func addMedia(_ content: SafeXML.Element) {
            add(content.attribute("url"), element: content, length: content.attribute("fileSize"),
                type: content.attribute("type"), image: content.attribute("medium") == "image")
        }

        for element in item.children("enclosure") + (namespace.isEmpty ? [] : item.children("enclosure", namespace: namespace)) {
            add(element.attribute("url"), element: element, length: element.attribute("length"), type: element.attribute("type"))
        }
        // Atom links, in an Atom entry or borrowed by RSS.
        let atomLinks = item.children("link", namespace: NS.atom)
            + (format == .atom && namespace != NS.atom ? item.children("link", namespace: namespace) : [])
        for element in atomLinks where element.attribute("rel") == "enclosure" {
            add(element.attribute("href"), element: element, length: element.attribute("length"), type: element.attribute("type"))
        }
        for element in item.children("content", namespace: NS.media) { addMedia(element) }
        // The members of a group are renditions of one thing, so only one of them is taken.
        for group in item.children("group", namespace: NS.media) {
            let members = group.children("content", namespace: NS.media).filter { $0.attribute("url") != nil }
            if let chosen = members.first(where: { $0.attribute("isDefault") == "true" }) ?? members.first { addMedia(chosen) }
        }
        for element in item.children("enclosure", namespace: NS.enclosure) {
            add(element.attribute("resource", namespace: NS.rdf) ?? element.attribute("url", namespace: NS.enclosure)
                    ?? element.attribute("url"),
                element: element,
                length: element.attribute("length", namespace: NS.enclosure) ?? element.attribute("length"),
                type: element.attribute("type", namespace: NS.enclosure) ?? element.attribute("type"))
        }
        // An article image is not what a feed with a real file is offering.
        if found.contains(where: { !$0.isImage }) { found.removeAll(where: \.isImage) }

        // Torrent feeds often give the magnet link or torrent file only as the item's link.
        if found.isEmpty {
            let magnets = item.children.filter { $0.name == "magnetURI" }.map { $0.textContent }
            for raw in magnets + links {
                if let url = downloadAddress(raw, base: item.baseURL), isTorrentAddress(url) {
                    add(raw, element: item, length: nil, type: url.isMagnet ? nil : torrentType)
                    break
                }
            }
        }
        return found.prefix(maximumEnclosures).map(\.enclosure)
    }

    static func isTorrentAddress(_ url: URL) -> Bool {
        url.isMagnet || url.path().lowercased().hasSuffix(".torrent")
    }

    // MARK: Values

    /// One line, bounded.
    private static func text(of element: SafeXML.Element?) -> String {
        guard let element else { return "" }
        var text = String(element.textContent.prefix(4 * maximumTitleLength))
        if element.attribute("type") == "html" {
            text = text.replacingOccurrences(of: "<[^<>]{0,200}>", with: "", options: .regularExpression)
        }
        let line = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(line.prefix(maximumTitleLength))
    }

    private static func webAddress(_ raw: String, base: URL?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumAddressBytes,
              let url = URL(string: trimmed, relativeTo: base)?.absoluteURL, url.isWebURL else { return nil }
        return url
    }

    /// A web address, or a magnet link exactly as written. Every other scheme is dropped.
    private static func downloadAddress(_ raw: String, base: URL?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("magnet:") {
            guard trimmed.utf8.count <= maximumAddressBytes else { return nil }
            return URL(string: trimmed)
        }
        return webAddress(trimmed, base: base)
    }
}

extension URL {
    var isMagnet: Bool { scheme?.lowercased() == "magnet" }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
