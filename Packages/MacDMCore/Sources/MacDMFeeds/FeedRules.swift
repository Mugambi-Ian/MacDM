import CryptoKit
import Foundation
import MacDMModels

/// One include or exclude entry: a substring, or a regular expression when wrapped in slashes.
public struct FeedFilter: Sendable {
    public static let maximumPatternLength = 500
    static let maximumSubjectLength = 1_000
    static let matchLimit: Duration = .milliseconds(100)

    private enum Kind {
        case substring(String)
        case expression(NSRegularExpression)
        case invalid
    }

    private let kind: Kind

    /// nil for a blank entry, which filters nothing.
    public init?(_ entry: String) {
        let entry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.isEmpty else { return nil }
        if entry.count >= 3, entry.hasPrefix("/"), entry.hasSuffix("/") {
            let pattern = String(entry.dropFirst().dropLast())
            if pattern.count <= Self.maximumPatternLength,
               let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                kind = .expression(expression)
            } else {
                kind = .invalid
            }
        } else {
            kind = .substring(entry)
        }
    }

    /// False for a `/…/` entry that is not a usable expression; the editor shows it.
    public var isValid: Bool { if case .invalid = kind { false } else { true } }

    /// `ifUndecided` is the answer for an expression that is invalid or runs too long.
    func matches(_ title: String, ifUndecided: Bool) -> Bool {
        let subject = String(title.prefix(Self.maximumSubjectLength))
        switch kind {
        case .substring(let text):
            return subject.range(of: text, options: .caseInsensitive) != nil
        case .invalid:
            return ifUndecided
        case .expression(let expression):
            let deadline = ContinuousClock.now.advanced(by: Self.matchLimit)
            var found = false, gaveUp = false
            expression.enumerateMatches(in: subject, options: [.reportProgress],
                                        range: NSRange(subject.startIndex..., in: subject)) { result, flags, stop in
                if result != nil {
                    found = true
                    stop.pointee = true
                } else if flags.contains(.internalError) || ContinuousClock.now > deadline {
                    gaveUp = true
                    stop.pointee = true
                }
            }
            return found || (gaveUp && ifUndecided)
        }
    }
}

enum FeedRules {
    static let noFile = "no downloadable file"
    static let noInclude = "does not match an include filter"
    static let excluded = "matches an exclude filter"
    static let wrongSize = "outside the size limits"
    static let torrentUnsupported = "torrent not supported"

    struct Verdict {
        /// The enclosures to download; empty when rejected.
        var enclosures: [Enclosure] = []
        var reason: String?
    }

    static func judge(_ item: FeedItem, by feed: Feed) -> Verdict {
        guard !item.enclosures.isEmpty else { return Verdict(reason: noFile) }
        // When in doubt, do not download: an include that cannot be decided fails, an exclude matches.
        let include = feed.include.compactMap(FeedFilter.init)
        if !include.isEmpty, !include.contains(where: { $0.matches(item.title, ifUndecided: false) }) {
            return Verdict(reason: noInclude)
        }
        if feed.exclude.compactMap(FeedFilter.init).contains(where: { $0.matches(item.title, ifUndecided: true) }) {
            return Verdict(reason: excluded)
        }
        let sized = item.enclosures.filter { enclosure in
            guard let length = enclosure.length else { return true }
            if let minimum = feed.minimumSize, length < minimum { return false }
            if let maximum = feed.maximumSize, maximum > 0, length > maximum { return false }
            return true
        }
        return sized.isEmpty ? Verdict(reason: wrongSize) : Verdict(enclosures: sized)
    }

    static func isTorrent(_ enclosure: Enclosure) -> Bool {
        enclosure.type == SyndicationFeed.torrentType || SyndicationFeed.isTorrentAddress(enclosure.url)
    }

    /// The one place that decides what kind of job an enclosure becomes.
    ///
    /// `JobKind` has no torrent case yet, so a torrent is handed over with its address intact,
    /// `kind` nil, and the torrent content type. When the case exists, return `.torrent` here.
    static func draftKind(for enclosure: Enclosure) -> (kind: JobKind?, mimeType: String?) {
        isTorrent(enclosure) ? (nil, SyndicationFeed.torrentType) : (nil, enclosure.type)
    }

    /// Where a feed's downloads go. nil leaves the queue's default, with category sorting.
    static func destination(for feed: Feed, downloadDirectory: String) -> String? {
        let base = feed.destinationDirectory?.nonEmpty
        guard feed.subfolderPerFeed else { return base }
        let name = FileName.sanitise(feed.title.nonEmpty ?? feed.url.host() ?? "Feed")
        return URL(filePath: base ?? downloadDirectory, directoryHint: .isDirectory)
            .appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
    }

    static func draft(for enclosure: Enclosure, of item: FeedItem, in feed: Feed, destination: String?) -> JobDraft {
        let (address, authorization) = enclosure.url.isMagnet ? (enclosure.url, nil) : enclosure.url.separatingUserInfo()
        let (kind, mimeType) = draftKind(for: enclosure)
        return JobDraft(
            url: address, origin: .feed(id: feed.id, itemGUID: item.id), kind: kind,
            expectedSize: enclosure.length, mimeType: mimeType, destinationDirectory: destination,
            category: feed.category, request: RequestContext(referer: item.link),
            secrets: JobSecrets(authorization: authorization), startPaused: feed.startPaused)
    }

    /// Item ids are stored as given unless absurdly long.
    static func boundedID(_ id: String) -> String {
        id.utf8.count <= 2_048 ? id : "sha256:" + digest(id)
    }

    /// The compact form of an id kept after its item is dropped.
    static func digest(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
