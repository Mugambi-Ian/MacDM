import Foundation

/// What the owner has chosen for one torrent (spec/13 sections 20.8 to 20.11). Its download limit is
/// `Job.speedLimit`, as for every other download.
public struct TorrentOptions: Codable, Sendable, Equatable {
    /// Bytes per second. nil: only the global limit counts.
    public var uploadLimit: Int64?
    /// nil: `Settings.torrentMaxPeersPerTorrent`.
    public var maximumPeers: Int?
    /// nil: `Settings.torrentUploadSlots`.
    public var uploadSlots: Int?
    /// The global limits for downloading and uploading do not apply to this torrent.
    public var ignoresGlobalLimits: Bool
    /// "Download in order".
    public var inOrder: Bool
    /// "First and last pieces first", of every wanted file.
    public var firstAndLastFirst: Bool
    /// Shows each piece to one peer at a time while this Mac has the only complete copy. The client
    /// turns it off when another seed appears.
    public var superSeeding: Bool
    /// "Force Start": runs whatever the limits on active torrents say.
    public var isForced: Bool
    /// "Skip hash check": files that are there already, with the right sizes, are taken as they are.
    public var skipsCheck: Bool

    public init(uploadLimit: Int64? = nil, maximumPeers: Int? = nil, uploadSlots: Int? = nil, ignoresGlobalLimits: Bool = false,
                inOrder: Bool = false, firstAndLastFirst: Bool = false, superSeeding: Bool = false, isForced: Bool = false,
                skipsCheck: Bool = false) {
        self.uploadLimit = uploadLimit
        self.maximumPeers = maximumPeers
        self.uploadSlots = uploadSlots
        self.ignoresGlobalLimits = ignoresGlobalLimits
        self.inOrder = inOrder
        self.firstAndLastFirst = firstAndLastFirst
        self.superSeeding = superSeeding
        self.isForced = isForced
        self.skipsCheck = skipsCheck
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uploadLimit = try c.decodeIfPresent(Int64.self, forKey: .uploadLimit)
        maximumPeers = try c.decodeIfPresent(Int.self, forKey: .maximumPeers)
        uploadSlots = try c.decodeIfPresent(Int.self, forKey: .uploadSlots)
        ignoresGlobalLimits = try c.value(.ignoresGlobalLimits, or: false)
        inOrder = try c.value(.inOrder, or: false)
        firstAndLastFirst = try c.value(.firstAndLastFirst, or: false)
        superSeeding = try c.value(.superSeeding, or: false)
        isForced = try c.value(.isForced, or: false)
        skipsCheck = try c.value(.skipsCheck, or: false)
    }

    /// Without values that make no sense: a limit of 0 or less means none.
    public var normalised: TorrentOptions {
        var options = self
        options.uploadLimit = uploadLimit.flatMap { $0 > 0 ? $0 : nil }
        options.maximumPeers = maximumPeers.flatMap { $0 > 0 ? min($0, 2_000) : nil }
        options.uploadSlots = uploadSlots.flatMap { $0 > 0 ? min($0, 200) : nil }
        return options
    }
}

/// How the space for the files of a torrent is taken (spec/13 section 20.12).
public enum TorrentPreallocation: String, Codable, Sendable, CaseIterable {
    /// Files have their full length at once and take space as they fill.
    case sparse
    /// All of the space is taken before the download begins.
    case full
}

/// Why the files of a download, or a folder of them, could not be moved, renamed, found or deleted.
/// Nothing has changed then.
public enum TorrentFilesError: Error, Sendable, Equatable {
    /// Not now: the torrent is busy, is gone, or has no files yet.
    case notAvailable
    case cancelled
    case invalidName
    /// Something with this name is there already.
    case nameTaken(String)
    case folderMissing(String)
    /// The files are not where they should be, or have other sizes.
    case filesMissing
    case diskFull
    case permissionDenied(String)
    case disk(errno: Int32)
    /// The file of a download that is not a torrent is no longer where it was saved.
    case fileMissing(String)
    /// A folder of macOS, a whole disk, or the folder that new downloads are saved in.
    case folderKept(String)

    /// For an alert.
    public var message: String {
        switch self {
        case .notAvailable: "This is not possible right now."
        case .cancelled: "Cancelled."
        case .invalidName: "This name is not valid."
        case .nameTaken(let name): "\u{201C}\(name)\u{201D} already exists there."
        case .folderMissing(let path): "The folder \u{201C}\(path)\u{201D} does not exist."
        case .filesMissing: "The files of this torrent are not there, or have other sizes."
        case .diskFull: "There is not enough free space there."
        case .permissionDenied(let path): "MacDM may not write to \u{201C}\(path)\u{201D}."
        case .disk(let code): "The disk reported an error: \(String(cString: strerror(code)))."
        case .fileMissing(let name): "\u{201C}\(name)\u{201D} is no longer where it was saved."
        case .folderKept(let name): "MacDM does not rename \u{201C}\(name)\u{201D}: macOS or MacDM itself relies on that name."
        }
    }
}
