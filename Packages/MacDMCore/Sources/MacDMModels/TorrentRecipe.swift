import Foundation

/// What the owner says about a torrent to be made (spec/13 section 20.13).
public struct TorrentRecipe: Sendable, Equatable {
    /// A file or a folder.
    public var source: URL
    public var version: TorrentMetaVersion
    /// A power of two from `smallestPiece` to `largestPiece`. nil: `automaticPieceLength`.
    public var pieceLength: Int64?
    /// Tiers of addresses.
    public var trackers: [[String]]
    public var webSeeds: [String]
    /// Peers come from the trackers only.
    public var isPrivate: Bool
    public var comment: String
    /// Sites use it to tell their torrents of the same files apart: it changes the info-hash.
    public var sourceTag: String
    /// Also files whose names begin with a point, such as `.DS_Store` and `._x`, and what is in such folders.
    public var includesHiddenFiles: Bool

    public static let smallestPiece: Int64 = 16 * 1024
    public static let largestPiece: Int64 = 16 * 1024 * 1024
    public static let pieceLengths: [Int64] = (14...24).map { 1 << $0 }

    public init(source: URL, version: TorrentMetaVersion = .hybrid, pieceLength: Int64? = nil, trackers: [[String]] = [], webSeeds: [String] = [],
                isPrivate: Bool = false, comment: String = "", sourceTag: String = "", includesHiddenFiles: Bool = false) {
        self.source = source
        self.version = version
        self.pieceLength = pieceLength
        self.trackers = trackers
        self.webSeeds = webSeeds
        self.isPrivate = isPrivate
        self.comment = comment
        self.sourceTag = sourceTag
        self.includesHiddenFiles = includesHiddenFiles
    }

    /// The smallest that gives no more than 2,000 pieces, which is then more than 1,000.
    public static func automaticPieceLength(_ totalBytes: Int64) -> Int64 {
        pieceLengths.first { totalBytes <= $0 * 2_000 } ?? largestPiece
    }

    /// From a text field: one tracker in each line, and an empty line between tiers.
    public static func trackers(_ text: String) -> [[String]] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .split(separator: "").map(Array.init)
    }
}

/// What would go into the torrent, before anything is read.
public struct TorrentRecipeSummary: Sendable, Equatable {
    public var name: String
    public var fileCount: Int
    public var totalBytes: Int64
    /// The one that was chosen, or the automatic one.
    public var pieceLength: Int64
    public var pieceCount: Int

    public init(name: String, fileCount: Int, totalBytes: Int64, pieceLength: Int64, pieceCount: Int) {
        self.name = name
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.pieceLength = pieceLength
        self.pieceCount = pieceCount
    }
}

public struct CreatedTorrent: Sendable, Equatable {
    public var name: String
    /// Contents of the `.torrent` file.
    public var data: Data
    /// `files` have the names they have on this Mac.
    public var state: TorrentState
    /// With the trackers.
    public var magnet: String

    public init(name: String, data: Data, state: TorrentState, magnet: String) {
        self.name = name
        self.data = data
        self.state = state
        self.magnet = magnet
    }
}

public enum TorrentCreationError: Error, Sendable, Equatable {
    case sourceMissing
    /// No file, or only empty ones.
    case empty
    case tooManyFiles
    case tooLarge
    case invalidPieceLength
    /// Not the address itself, which can contain a passkey.
    case invalidTracker
    case invalidWebSeed
    /// A name that other systems could not store, such as one with a backslash.
    case invalidName(String)
    case cannotRead(String)
    /// A file was changed while it was read.
    case changed(String)
    case cannotWrite

    /// For an alert.
    public var message: String {
        switch self {
        case .sourceMissing: "The file or folder does not exist."
        case .empty: "There is nothing in it to share."
        case .tooManyFiles: "There are too many files for one torrent."
        case .tooLarge: "This is too large for one torrent with this piece size."
        case .invalidPieceLength: "The piece size must be a power of two from 16 KB to 16 MB."
        case .invalidTracker: "One of the tracker addresses is not valid."
        case .invalidWebSeed: "One of the web seed addresses is not valid."
        case .invalidName(let name): "\u{201C}\(name)\u{201D} cannot be used in a torrent."
        case .cannotRead(let name): "\u{201C}\(name)\u{201D} cannot be read."
        case .changed(let name): "\u{201C}\(name)\u{201D} was changed while it was read."
        case .cannotWrite: "The torrent file could not be saved."
        }
    }
}
