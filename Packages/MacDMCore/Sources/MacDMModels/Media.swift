import Foundation

// HLS and DASH (spec/08 section 1).

public struct MediaManifest: Sendable, Equatable {
    /// `.hls` or `.dash`.
    public var kind: JobKind
    public var title: String?
    public var duration: Duration?
    public var videoOptions: [VideoOption]
    public var audioOptions: [AudioOption]
    public var subtitleOptions: [SubtitleOption]
    public var protection: Protection
    public var isLive: Bool

    public init(kind: JobKind, title: String? = nil, duration: Duration? = nil, videoOptions: [VideoOption] = [],
                audioOptions: [AudioOption] = [], subtitleOptions: [SubtitleOption] = [],
                protection: Protection = .none, isLive: Bool = false) {
        self.kind = kind
        self.title = title
        self.duration = duration
        self.videoOptions = videoOptions
        self.audioOptions = audioOptions
        self.subtitleOptions = subtitleOptions
        self.protection = protection
        self.isLive = isLive
    }
}

public struct VideoOption: Sendable, Equatable, Identifiable {
    public var id: String
    /// nil when the playlist does not say.
    public var width: Int?
    public var height: Int?
    /// Bits per second.
    public var bitrate: Int?
    /// RFC 6381 strings.
    public var codecs: [String]
    public var frameRate: Double?

    public init(id: String, width: Int? = nil, height: Int? = nil, bitrate: Int? = nil, codecs: [String] = [], frameRate: Double? = nil) {
        self.id = id
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.codecs = codecs
        self.frameRate = frameRate
    }
}

public struct AudioOption: Sendable, Equatable, Identifiable {
    public var id: String
    /// BCP 47.
    public var language: String?
    public var name: String?
    public var channels: Int?
    public var bitrate: Int?
    public var codecs: [String]
    public var isDefault: Bool

    public init(id: String, language: String? = nil, name: String? = nil, channels: Int? = nil, bitrate: Int? = nil,
                codecs: [String] = [], isDefault: Bool = false) {
        self.id = id
        self.language = language
        self.name = name
        self.channels = channels
        self.bitrate = bitrate
        self.codecs = codecs
        self.isDefault = isDefault
    }
}

/// WebVTT only.
public struct SubtitleOption: Sendable, Equatable, Identifiable {
    public var id: String
    public var language: String?
    public var name: String?

    public init(id: String, language: String? = nil, name: String? = nil) {
        self.id = id
        self.language = language
        self.name = name
    }
}

public enum Protection: Sendable, Equatable {
    case none
    /// Transport encryption with an openly served key; supported.
    case aes128
    /// Refused.
    case drm(system: String)
}

public enum MediaContainer: String, Codable, Sendable, CaseIterable { case mp4, mkv }

public struct MediaSelection: Codable, Sendable, Equatable {
    public var videoID: String?
    public var audioIDs: [String]
    public var subtitleIDs: [String]
    public var container: MediaContainer

    public init(videoID: String? = nil, audioIDs: [String] = [], subtitleIDs: [String] = [], container: MediaContainer = .mp4) {
        self.videoID = videoID
        self.audioIDs = audioIDs
        self.subtitleIDs = subtitleIDs
        self.container = container
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        videoID = try c.decodeIfPresent(String.self, forKey: .videoID)
        audioIDs = try c.value(.audioIDs, or: [])
        subtitleIDs = try c.value(.subtitleIDs, or: [])
        container = try c.value(.container, or: .mp4)
    }
}

/// Contents of `media/<jobID>/state.json`.
public struct MediaResumeState: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version: Int
    public var jobID: Job.ID
    public var selection: MediaSelection
    public var tracks: [MediaTrackState]
    public var updatedAt: Date

    public init(version: Int = currentVersion, jobID: Job.ID, selection: MediaSelection, tracks: [MediaTrackState],
                updatedAt: Date = Date.now.roundedToMilliseconds) {
        self.version = version
        self.jobID = jobID
        self.selection = selection
        self.tracks = tracks
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.value(.version, or: Self.currentVersion)
        jobID = try c.decode(UUID.self, forKey: .jobID)
        selection = try c.decode(MediaSelection.self, forKey: .selection)
        tracks = try c.value(.tracks, or: [])
        updatedAt = try c.value(.updatedAt, or: Date(timeIntervalSince1970: 0))
    }
}

public enum MediaTrackKind: String, Codable, Sendable { case video, audio, subtitle }

public struct MediaTrackState: Codable, Sendable, Equatable {
    /// The option id from the manifest.
    public var id: String
    public var kind: MediaTrackKind
    /// Used to check that a refetched playlist is still the same one.
    public var mediaSequence: Int
    public var pieces: [MediaPieceState]

    public init(id: String, kind: MediaTrackKind, mediaSequence: Int = 0, pieces: [MediaPieceState]) {
        self.id = id
        self.kind = kind
        self.mediaSequence = mediaSequence
        self.pieces = pieces
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(MediaTrackKind.self, forKey: .kind)
        mediaSequence = try c.value(.mediaSequence, or: 0)
        pieces = try c.value(.pieces, or: [])
    }
}

/// A piece is present in full or not at all.
public struct MediaPieceState: Codable, Sendable, Equatable {
    /// File name inside the track's folder.
    public var file: String
    public var isDone: Bool
    /// Known once done.
    public var size: Int64?

    public init(file: String, isDone: Bool = false, size: Int64? = nil) {
        self.file = file
        self.isDone = isDone
        self.size = size
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        isDone = try c.value(.isDone, or: false)
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
    }
}
