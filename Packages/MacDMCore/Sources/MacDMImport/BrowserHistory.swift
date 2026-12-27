import CryptoKit
import Foundation
import MacDMModels

/// One row of `downloads`, bounded but not yet believed.
struct HistoryRow {
    enum State: Int64 {
        case inProgress = 0, complete, cancelled
        /// An old Chrome fault; Chrome itself shows these as cancelled.
        case bug
        case interrupted
    }

    var state: State?
    var danger: Int64?
    /// The last address of the chain, which is the one the file came from.
    var link: String?
    var firstLink: String?
    var referrer: String?
    var tabLink: String?
    var currentPath: String?
    var targetPath: String?
    var received: Int64
    var total: Int64?
    var started: Date?
    var ended: Date?
    var etag: String?
    var lastModified: String?
    /// Asked for with something other than GET, most often a form.
    var isFromForm = false
}

/// Goes through a profile's downloads, the newest first, one at a time.
struct HistoryReader {
    static let rowLimit = 200_000
    static let pathLimit = 4_096
    static let textLimit = 1_024
    private static let required: Set<String> = [
        "id", "current_path", "target_path", "start_time", "end_time", "received_bytes", "total_bytes", "state", "danger_type",
    ]

    let database: HistoryDatabase

    /// Returns how many rows there are beyond the limit.
    func forEach(limit: Int = rowLimit, _ body: (HistoryRow) throws -> Void) throws -> Int {
        let columns = try database.columns(of: "downloads")
        guard Self.required.isSubset(of: columns),
              Set(["id", "chain_index", "url"]).isSubset(of: try database.columns(of: "downloads_url_chains"))
        else { throw HistoryProblem.unknownFormat }

        let count = try database.prepare("SELECT count(*) FROM downloads")
        let rows = try count.step() ? count.integer(0) ?? 0 : 0

        // Only the numbers are sorted, so that a long history is never in memory as a whole.
        var ids: [Int64] = []
        let order = try database.prepare("SELECT id FROM downloads ORDER BY start_time DESC, id DESC LIMIT ?1")
        order.bind(Int64(limit))
        while try order.step() { if let id = order.integer(0) { ids.append(id) } }

        // Older versions lack some of these.
        func optional(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
        let row = try database.prepare("""
            SELECT state, danger_type, current_path, target_path, received_bytes, total_bytes, start_time, end_time,
                \(optional("referrer")), \(optional("tab_url")), \(optional("etag")), \(optional("last_modified")),
                (SELECT url FROM downloads_url_chains AS c WHERE c.id = d.id ORDER BY chain_index DESC LIMIT 1),
                (SELECT url FROM downloads_url_chains AS c WHERE c.id = d.id ORDER BY chain_index LIMIT 1),
                \(optional("http_method"))
            FROM downloads AS d WHERE d.id = ?1
            """)
        for id in ids {
            try Task.checkCancellation()
            row.reset()
            row.bind(id)
            guard try row.step() else { continue }
            let link = URLExtraction.maximumLength
            try body(HistoryRow(
                state: row.integer(0).flatMap(HistoryRow.State.init(rawValue:)), danger: row.integer(1),
                link: row.text(12, limit: link), firstLink: row.text(13, limit: link),
                referrer: row.text(8, limit: link), tabLink: row.text(9, limit: link),
                currentPath: row.text(2, limit: Self.pathLimit), targetPath: row.text(3, limit: Self.pathLimit),
                received: max(row.integer(4) ?? 0, 0), total: row.integer(5).flatMap { $0 > 0 ? $0 : nil },
                started: Self.date(row.integer(6)), ended: Self.date(row.integer(7)),
                etag: row.text(10, limit: Self.textLimit), lastModified: row.text(11, limit: Self.textLimit),
                isFromForm: row.text(14, limit: Self.textLimit).map { $0.uppercased() != "GET" } ?? false))
        }
        return Int(clamping: max(rows - Int64(limit), 0))
    }

    /// Microseconds since 1601. nil for "never" and for what is not between 1970 and the year 9999.
    static func date(_ stamp: Int64?) -> Date? {
        guard let stamp, stamp > 0 else { return nil }
        let seconds = Double(stamp) / 1_000_000 - 11_644_473_600
        guard seconds > 0, seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds).roundedToMilliseconds
    }
}

/// What a row can become in MacDM.
public enum BrowserDownloadKind: String, CaseIterable, Sendable, Codable {
    /// Finished, and its file is where the browser put it.
    case finished
    /// Interrupted, or still under way when the browser was closed.
    case unfinished
    /// The owner stopped it.
    case cancelled
    /// Finished, but its file has been moved or deleted since.
    case missingFile
}

/// Why a row is never imported.
public enum BrowserLeftOutReason: String, CaseIterable, Sendable, Codable {
    /// The browser warned about it and the owner did not keep it.
    case dangerous
    /// Made inside the page, a local file, or part of an extension.
    case unsupportedLink
    /// Its link alone does not bring the same file again.
    case fromForm
    case alreadyInMacDM
    /// A later entry of the same history has the same file or link.
    case repeated
    /// The browser is open and has not finished with it.
    case stillDownloading
    /// The entry does not say what was downloaded, or where.
    case unusable
    /// More than are read or imported in one go.
    case tooMany
}

/// An entry that can be imported. Its job is made only when it is, so that counting stays quick.
struct HistoryItem {
    var kind: BrowserDownloadKind
    /// Only for unfinished downloads that have a partial file.
    var partial: Result<BrowserPartial.Candidate, AdoptionRefusal>?
    let makeJob: () -> Job
}

/// Turns rows into downloads, and keeps out what is already there.
struct HistorySorter {
    enum Verdict {
        case item(HistoryItem)
        case leftOut(BrowserLeftOutReason)
    }

    /// Accepted by the owner, found harmless, or allowed by a policy. Anything else, and any number
    /// that is not known, counts as dangerous.
    private static let harmless: Set<Int64> = [0, 6, 9, 15, 16]

    var browser: ChromiumBrowser
    var isRunning: Bool
    var downloadDirectory: String
    /// Where MacDM may not put anything: the browsers' folders and its own data.
    var forbidden: ForbiddenPlaces
    var now: Date
    private var known: KnownDownloads
    private var seen = Seen()
    private var places: [String: Bool] = [:]

    init(browser: ChromiumBrowser, isRunning: Bool, downloadDirectory: String, forbidden: ForbiddenPlaces, known: KnownDownloads, now: Date) {
        self.browser = browser
        self.isRunning = isRunning
        self.downloadDirectory = downloadDirectory
        self.forbidden = forbidden
        self.known = known
        self.now = now
    }

    private struct Seen {
        struct Link: Hashable {
            var address: Fingerprint
            var size: Int64
        }

        var paths: Set<Fingerprint> = []
        /// By kind, so that what is found does not depend on which kinds are wanted.
        var links: [BrowserDownloadKind: Set<Link>] = [:]
    }

    mutating func sort(_ row: HistoryRow) -> Verdict {
        guard let state = row.state else { return .leftOut(.unusable) }
        guard let danger = row.danger, Self.harmless.contains(danger) else { return .leftOut(.dangerous) }
        guard let link = row.link else { return .leftOut(.unusable) }
        guard let url = Self.webAddress(link) else { return .leftOut(.unsupportedLink) }
        if state == .inProgress, isRunning { return .leftOut(.stillDownloading) }

        let target = row.targetPath.flatMap(Target.init)
        var kind: BrowserDownloadKind
        var size = row.total
        switch state {
        case .complete:
            // The owner can move a finished file to the Trash from the list.
            guard let target, !isForbidden(target.directory) else { return .leftOut(.unusable) }
            if let present = target.fileSize {
                kind = .finished
                // The owner may have changed the file since.
                size = present
            } else if target.isTaken {
                return .leftOut(.unusable)
            } else {
                kind = .missingFile
                size = row.total ?? (row.received > 0 ? row.received : nil)
            }
        case .inProgress, .interrupted: kind = .unfinished
        case .cancelled, .bug: kind = .cancelled
        }

        if row.isFromForm, kind == .unfinished || kind == .cancelled { return .leftOut(.fromForm) }

        // The same download, by the size the browser recorded or the one the file has now.
        let address = Fingerprint(url.absoluteString)
        if known.contains(path: target?.path, link: address, sizes: [size, row.total]) { return .leftOut(.alreadyInMacDM) }
        if kind == .finished || kind == .missingFile, let path = target?.path {
            guard seen.paths.insert(Fingerprint(path)).inserted else { return .leftOut(.repeated) }
        }
        // Two files from one link are both there, but nothing is fetched or listed as gone twice.
        let mark = Seen.Link(address: address, size: row.total ?? 0)
        if kind == .finished {
            seen.links[.finished, default: []].insert(mark)
        } else {
            guard seen.links[.finished]?.contains(mark) != true, seen.links[kind, default: []].insert(mark).inserted
            else { return .leftOut(.repeated) }
        }

        // A cancelled download has no partial file: the browser deleted it.
        let partial = kind == .unfinished ? BrowserPartial.find(row, size: size, now: now) : nil
        let maker = maker
        return .item(HistoryItem(kind: kind, partial: partial) { maker.job(for: row, kind: kind, url: url, size: size, target: target) })
    }

    /// Most of a history is in a few folders, so each is looked at once.
    private mutating func isForbidden(_ directory: String) -> Bool {
        if let known = places[directory] { return known }
        let result = forbidden.contains(directory)
        if places.count < 10_000 { places[directory] = result }
        return result
    }

    private var maker: JobMaker { JobMaker(browser: browser, downloadDirectory: downloadDirectory, forbidden: forbidden, now: now) }

    private struct JobMaker {
        var browser: ChromiumBrowser
        var downloadDirectory: String
        var forbidden: ForbiddenPlaces
        var now: Date

        func job(for row: HistoryRow, kind: BrowserDownloadKind, url: URL, size: Int64?, target: Target?) -> Job {
            let isComplete = kind == .finished || kind == .missingFile
            var directory = target?.directory ?? downloadDirectory
            if !isComplete, forbidden.contains(directory) { directory = downloadDirectory }
            let addressName = url.lastPathComponent == "/" ? "" : url.lastPathComponent
            let created = row.started ?? row.ended ?? now
            return Job(
                name: FileName.sanitise(target?.name ?? addressName), explicitName: target != nil, sources: [Source(url: url)],
                destinationDirectory: directory, finalPath: isComplete ? target?.path : nil, totalBytes: size,
                receivedBytes: isComplete ? size ?? 0 : 0, status: isComplete ? .completed : .paused,
                request: RequestContext(referer: HistorySorter.referrer(of: row, for: url)),
                origin: .browserHistory(name: browser.name, adopted: false), createdAt: created,
                startedAt: isComplete ? created : nil, completedAt: isComplete ? row.ended ?? created : nil)
        }
    }

    /// `http` or `https`, without a user name and password, which are not carried over.
    private static func webAddress(_ text: String) -> URL? {
        guard let url = URL(string: text), url.isWebURL else { return nil }
        guard url.user() != nil || url.password() != nil else { return url }
        let clean = url.separatingUserInfo().url
        return clean.user() == nil && clean.password() == nil ? clean : nil
    }

    /// The page the download came from, cut down as browsers do: whole for the same site, the site
    /// alone for another, and nothing from a secure page to an insecure address.
    static func referrer(of row: HistoryRow, for url: URL) -> URL? {
        for text in [row.referrer, row.tabLink, row.firstLink == row.link ? nil : row.firstLink] {
            guard let text, let page = webAddress(text), var parts = URLComponents(url: page, resolvingAgainstBaseURL: true) else { continue }
            if page.scheme?.lowercased() == "https", url.scheme?.lowercased() == "http" { return nil }
            parts.fragment = nil
            if page.scheme?.lowercased() != url.scheme?.lowercased() || page.host()?.lowercased() != url.host()?.lowercased() || page.port != url.port {
                parts.path = "/"
                parts.query = nil
            }
            return parts.url
        }
        return nil
    }

    /// Where the browser put the file, when that is an ordinary absolute path.
    private struct Target {
        var path: String
        var directory: String
        var name: String

        init?(_ text: String) {
            // By bytes, as the system does: a combining mark after a slash does not hide it.
            guard text.hasPrefix("/"), let slash = text.utf8.lastIndex(of: UInt8(ascii: "/")), slash > text.startIndex else { return nil }
            let name = String(decoding: text.utf8[text.utf8.index(after: slash)...], as: UTF8.self)
            let folders = text.utf8[..<slash].split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
            guard name.isPlainFileName, !folders.isEmpty, !folders.contains("."), !folders.contains("..") else { return nil }
            path = text
            self.name = name
            directory = "/" + folders.joined(separator: "/")
        }

        /// nil unless an ordinary file is there. It is not opened.
        var fileSize: Int64? {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG ? info.st_size : nil
        }

        /// Something is there, whatever it is.
        var isTaken: Bool {
            var info = stat()
            return lstat(path, &info) == 0
        }
    }
}

/// 128 bits of a SHA-256: enough to tell downloads apart without keeping their names and links.
struct Fingerprint: Hashable {
    private let high: UInt64
    private let low: UInt64

    init(_ text: String) {
        // Two spellings of an accented letter are the same file.
        let words = SHA256.hash(data: Data(text.precomposedStringWithCanonicalMapping.utf8)).withUnsafeBytes {
            [$0.loadUnaligned(fromByteOffset: 0, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)]
        }
        (high, low) = (words[0], words[1])
    }
}

/// What the list holds before an import.
struct KnownDownloads {
    private var paths: Set<Fingerprint> = []
    /// The sizes known for each link; 0: not known.
    private var links: [Fingerprint: Set<Int64>] = [:]

    init(_ jobs: [Job]) { for job in jobs { add(job) } }

    mutating func add(_ job: Job) {
        paths.insert(Fingerprint(job.finalPath ?? job.destinationDirectory + "/" + job.name))
        if let url = job.primaryURL { links[Fingerprint(url.absoluteString), default: []].insert(job.totalBytes ?? 0) }
    }

    func contains(path: String?, link: Fingerprint, sizes: [Int64?]) -> Bool {
        if let path, paths.contains(Fingerprint(path)) { return true }
        guard let known = links[link] else { return false }
        // Without a size on either side the link alone has to do.
        return known.contains(0) || sizes.contains { $0 == nil || known.contains($0 ?? 0) }
    }
}

/// Folders that belong to browsers or to MacDM itself.
struct ForbiddenPlaces {
    private let roots: [String]

    init(_ folders: [URL]) { roots = folders.map(Self.resolved) }

    func contains(_ directory: String) -> Bool {
        let place = Self.resolved(URL(filePath: directory, directoryHint: .isDirectory))
        return roots.contains { place == $0 || place.hasPrefix($0 + "/") }
    }

    func isAround(_ directory: String) -> Bool {
        let place = Self.resolved(URL(filePath: directory, directoryHint: .isDirectory))
        return roots.contains { $0.hasPrefix(place + "/") }
    }

    private static func resolved(_ url: URL) -> String {
        url.resolvingSymlinksInPath().path(percentEncoded: false).lowercased().asAbsoluteDirectory ?? "/"
    }
}
