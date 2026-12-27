import Foundation
import MacDMModels

/// The download managers and torrent apps, besides HyperDM, whose lists MacDM can read (spec/15).
/// Each has a file format that its own project publishes.
public enum OtherApp: String, CaseIterable, Sendable, Identifiable, Codable {
    case transmission, qBittorrent, deluge, aria2, motrix

    public enum Kind: Sendable { case downloadManager, torrentApp }

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .transmission: "Transmission"
        case .qBittorrent: "qBittorrent"
        case .deluge: "Deluge"
        case .aria2: "aria2"
        case .motrix: "Motrix"
        }
    }

    public var kind: Kind {
        switch self {
        case .transmission, .qBittorrent, .deluge: .torrentApp
        case .aria2, .motrix: .downloadManager
        }
    }

    /// Where it keeps its list, below the home folder.
    var folder: String {
        switch self {
        case .transmission: "Library/Application Support/Transmission"
        case .qBittorrent: "Library/Application Support/qBittorrent"
        case .deluge: ".config/deluge"
        case .aria2: ".aria2"
        case .motrix: "Library/Application Support/Motrix"
        }
    }

    func reader(home: URL) -> any AppReading {
        switch self {
        case .transmission: TransmissionReader(home: home)
        case .qBittorrent: QBittorrentReader(home: home)
        case .deluge: DelugeReader(home: home)
        case .aria2, .motrix: AriaReader(app: self, home: home)
        }
    }
}

/// What an entry becomes in MacDM.
public enum OtherAppDownloadKind: String, CaseIterable, Sendable, Codable {
    /// Its file is complete and stays where it is.
    case finished
    case unfinished
    /// Its files are complete and stay where they are.
    case finishedTorrent
    /// Also a magnet link whose file list is not known yet.
    case unfinishedTorrent
}

/// Why an entry is not imported.
public enum OtherAppLeftOutReason: String, CaseIterable, Sendable, Codable {
    case alreadyInMacDM
    /// A second time in the same list, or in the list of another app.
    case repeated
    /// Not http, https or magnet.
    case unsupportedLink
    /// Its torrent file is not there or cannot be read.
    case noTorrent
    /// The entry itself is damaged or incomplete.
    case unusable
    /// More than are imported in one go.
    case tooMany
}

/// Why nothing of an app can be read.
public enum OtherAppProblem: Error, Sendable, Equatable {
    /// No permission, or a disk error.
    case unreadable
    case damaged
    /// qBittorrent can keep its list in an SQLite database instead of files.
    case database
    /// aria2 saves its list only when its settings name a file for it.
    case noSession
    case compressed

    public var message: String {
        switch self {
        case .unreadable: "Its list could not be read."
        case .damaged: "Its list is damaged and cannot be read."
        case .database: "It keeps its list in a database, which MacDM does not read. In its advanced settings, set the resume data storage to files."
        case .noSession: "It is not set to save its list (save-session in aria2.conf)."
        case .compressed: "It saves its list compressed, which MacDM does not read."
        }
    }
}

/// One line of an app's list, bounded but not yet believed.
enum AppEntry: Sendable {
    case torrent(TorrentEntry)
    case link(LinkEntry)
    case leftOut(OtherAppLeftOutReason)
}

struct TorrentEntry: Sendable {
    enum Source: Sendable {
        case file(String)
        case magnet(String)
    }

    /// What the app says it has. It is believed only for files that are there with their full size.
    enum Progress: Sendable {
        case unknown, nothing, everything
        /// One byte for each piece, lowest bit set: libtorrent.
        case pieces(Data)
        /// One bit for each 16 KiB, highest first: Transmission.
        case blocks(Data)
    }

    var source: Source
    /// Where the files go in the end.
    var directory: String?
    /// Other places where they can be until then.
    var otherDirectories: [String] = []
    /// Below the directory, for each file of the torrent, padding included; empty: not renamed.
    var paths: [String] = []
    /// For each file of the torrent, padding included.
    var unwanted: [Bool] = []
    /// Those that `unwanted` says nothing about.
    var isRestUnwanted = false
    var priorities: [Int] = []
    /// Names for files that are not complete.
    var suffix = ""
    /// Of a file next to the download that is there until it is complete.
    var controlSuffix: String?
    var progress = Progress.unknown
    var trackers: [[String]] = []
    var webSeeds: [String] = []
    var uploaded: Int64 = 0
    var added: Date?
    var completed: Date?
}

struct LinkEntry: Sendable {
    var links: [URL]
    /// The folder, and the name below it as the app was told. nil: from the link.
    var directory: String?
    var name: String?
    var isPaused = false
    var referrer: URL?
    var userAgent: String?
    var sha256: String?
}

/// Reads the list of one app. Opens files for reading only (`ReadOnlyFile`) and writes nothing.
protocol AppReading: Sendable {
    /// Its folder is there and holds something of it.
    func isPresent() -> Bool
    /// Throws an `OtherAppProblem` when nothing can be read, or `CancellationError`.
    func forEach(_ body: (AppEntry) throws -> Void) throws
}

enum AppFiles {
    static let torrentLimit = Int(TorrentLink.maximumFileSize)
    /// Of one torrent's progress. A big torrent has a long bit field and many names.
    static let resumeLimit = 32 * 1024 * 1024

    static func names(in directory: URL) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: path(directory)).sorted()
    }

    static func path(_ url: URL) -> String { url.path(percentEncoded: false) }

    static func read(_ file: URL, limit: Int, followSymbolicLink: Bool = false) throws -> Data {
        try ReadOnlyFile(path: path(file), followSymbolicLink: followSymbolicLink).readAll(limit: limit)
    }

    /// nil for "never", and for what is not between 1970 and the year 9999.
    static func date(_ seconds: Int64?) -> Date? {
        guard let seconds, seconds > 0, seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds))
    }

    /// Whole path or nothing.
    static func directory(_ text: String?) -> String? {
        guard var path = text, path.isAbsolutePath, path.utf8.count <= HistoryReader.pathLimit else { return nil }
        guard !path.split(separator: "/").contains("..") else { return nil }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
