import Foundation
import MacDMModels

/// A link found on the pasteboard, waiting for the owner's answer (spec/06 section 2.3).
public struct ClipboardOffer: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var url: URL
    public var fileName: String
    public var expires: Date

    public init(id: UUID = UUID(), url: URL, fileName: String, expires: Date) {
        self.id = id
        self.url = url
        self.fileName = fileName
        self.expires = expires
    }
}

/// Decides which copied links are worth offering (spec/06 section 2.2), and remembers the last 50
/// for 24 hours. Pure logic; the pasteboard itself is read by the app.
public struct ClipboardRules: Sendable {
    static let maximumCharacters = 4_096
    static let remembered = 50
    static let rememberedFor: TimeInterval = 24 * 60 * 60

    /// Oldest first.
    private var offered: [(key: String, date: Date)] = []

    public init() {}

    /// The links in `text` that qualify now. Each one returned is remembered as offered.
    public mutating func qualifying(in text: String, settings: Settings, existing: Set<URL>, now: Date) -> [URL] {
        // A character is at least one byte, so the first test bounds the cost of the second.
        guard text.utf8.count <= Self.maximumCharacters * 4, text.count <= Self.maximumCharacters else { return [] }
        offered.removeAll { now.timeIntervalSince($0.date) >= Self.rememberedFor }

        let taken = Set(existing.map(Self.key))
        var result: [URL] = []
        for url in Self.links(in: text) {
            let key = Self.key(url)
            guard Self.qualifies(url, settings: settings), !taken.contains(key),
                  !offered.contains(where: { $0.key == key }) else { continue }
            offered.append((key, now))
            result.append(url)
        }
        if offered.count > Self.remembered { offered.removeFirst(offered.count - Self.remembered) }
        return result
    }

    // MARK: Finding links

    /// Magnet links are taken out first: the web link detector would otherwise find pieces of the
    /// tracker addresses inside them.
    static func links(in text: String) -> [URL] {
        var magnets: [URL] = []
        var rest: [Substring] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            guard let start = word.range(of: "magnet:?", options: .caseInsensitive) else {
                rest.append(word)
                continue
            }
            rest.append(word[..<start.lowerBound])
            var link = word[start.lowerBound...]
            while let last = link.last, ".,;:!?'\")]}>»”’".contains(last) { link.removeLast() }
            if let url = URL(string: String(link)), infoHash(url) != nil, !magnets.contains(url) {
                magnets.append(url)
            }
        }
        return magnets + URLExtraction.urls(in: rest.joined(separator: " "))
    }

    /// The lowercased hash of a magnet link (spec/13 section 1), else nil: the version 1 hash if there
    /// is one, otherwise the 64 characters of the version 2 hash.
    static func infoHash(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "magnet",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        var version2: String?
        for item in items where item.name.lowercased() == "xt" {
            guard let value = item.value?.lowercased() else { continue }
            if value.hasPrefix("urn:btmh:1220") {
                let hash = value.dropFirst("urn:btmh:1220".count)
                if version2 == nil, hash.utf8.count == 64, hash.utf8.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) { version2 = String(hash) }
                continue
            }
            guard value.hasPrefix("urn:btih:") else { continue }
            let hash = value.dropFirst("urn:btih:".count)
            let isHex = hash.count == 40 && hash.allSatisfy(\.isHexDigit)
            let isBase32 = hash.count == 32 && hash.allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".contains($0) }
            if isHex || isBase32 { return String(hash) }
        }
        return version2
    }

    private static func key(_ url: URL) -> String {
        if let hash = infoHash(url) { return "btih:" + hash }
        return url.separatingUserInfo().url.absoluteString
    }

    // MARK: The capture rule

    static func qualifies(_ url: URL, settings: Settings) -> Bool {
        if infoHash(url) != nil { return true }
        guard url.isWebURL, let host = url.host()?.lowercased() else { return false }
        if CaptureRules.isListed(host: host, in: settings.captureBlockedSites) { return false }
        if CaptureRules.isListed(host: host, in: settings.captureAllowedSites) { return true }

        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        // Torrent files, and streams where they are supported, qualify whatever the list says.
        if ext == "torrent" || Features.streamingVideo && JobKind.stream(url: url) != nil { return true }
        let listed = Set(settings.captureExtensions.map { $0.lowercased() })
        if listed.contains(ext) { return true }
        // Numbered volumes count when their archive type is listed.
        guard let volume = ArchiveSet.identify(fileName: name) else { return false }
        switch volume.style {
        case .partNRar, .rNN: return listed.contains("rar")
        case .sevenZipNNN: return listed.contains("7z")
        case .zipNNN, .zNN: return listed.contains("zip")
        case .genericSplit: return false
        }
    }
}
