import Foundation
import MacDMEngine
import MacDMModels

// What every manifest format is turned into. Downloading, resuming, and merging know only these
// types, so a format is added by conforming to `ManifestFormat` and listing it in `ManifestFormats`.

/// Limits on what a manifest may ask for. Nothing in a manifest is trusted.
enum MediaLimits {
    static let manifestBytes = 5 * 1024 * 1024
    static let options = 1000
    /// Two-second pieces for more than a day.
    static let pieces = 50_000
    static let pieceBytes: Int64 = 4 << 30
    static let subtitleBytes: Int64 = 32 << 20
    static let addressLength = 16 * 1024
    /// Longest stream, in seconds: a week.
    static let duration = 7.0 * 24 * 3600
}

/// One way of describing a stream. Implementations are pure apart from what they load.
protocol ManifestFormat: Sendable {
    /// Whether a document is of this format.
    static func recognises(_ document: ManifestDocument) -> Bool
    /// What can be chosen. Throws `EngineError` for whatever is refused (spec/08 section 1).
    static func inspect(_ document: ManifestDocument, settings: Settings, loader: any ManifestLoading) async throws -> MediaManifest
    /// Every piece of the selected tracks.
    static func plan(_ document: ManifestDocument, selection: MediaSelection, loader: any ManifestLoading) async throws -> MediaPlan
}

enum ManifestFormats {
    static let all: [any ManifestFormat.Type] = [HLSFormat.self, DASHFormat.self]

    static func format(of document: ManifestDocument) throws(EngineError) -> any ManifestFormat.Type {
        guard let format = all.first(where: { $0.recognises(document) }) else { throw .manifestInvalid("not a stream playlist") }
        return format
    }
}

struct ManifestDocument: Sendable {
    /// After redirects; relative addresses are resolved against it.
    var url: URL
    var data: Data
}

/// Fetches manifests with the job's headers and cookies.
protocol ManifestLoading: Sendable {
    /// At most `MediaLimits.manifestBytes`. Throws `EngineError`.
    func load(_ url: URL) async throws -> ManifestDocument
    /// What a byte range of a file reveals about all of it. nil when the server does not serve ranges.
    /// Throws `EngineError`.
    func facts(about url: URL) async throws -> FileFacts?
}

extension ManifestLoading {
    func facts(about url: URL) async throws -> FileFacts? { nil }
}

struct FileFacts: Sendable, Equatable {
    var size: Int64
    /// What the server says to tell versions of the file apart.
    var validator: String?
}

struct MediaPlan: Sendable {
    var tracks: [TrackPlan]
    /// Fetched before the pieces, in full, on every start that still needs pieces.
    var keys: [KeyPlan] = []
    /// Seconds.
    var duration: Double
    var warnings: [String] = []
    /// Set when the tracks cannot go into the container the owner chose.
    var container: MediaContainer?
}

struct TrackPlan: Sendable {
    /// The option id from the manifest.
    var id: String
    var kind: MediaTrackKind
    /// Compared when a playlist is fetched again.
    var mediaSequence: Int
    var pieces: [PiecePlan]
    var assembly: Assembly
    /// Bits per second, for the first estimate of the size.
    var bitrate: Int?
    /// RFC 6381; empty when unknown.
    var codecs: [String] = []
    /// The language of an audio or subtitle track, for the merged file.
    var language: String?
    /// A video track that also carries the sound.
    var carriesAudio = false
    /// The periods of a DASH stream, when there are several. Each has a beginning of its own.
    var parts: [MediaPart] = []

    enum Assembly: Sendable, Equatable {
        /// ffmpeg reads the pieces through this local playlist, which names local files only.
        case playlist(String)
        /// The pieces are appended to one another in order: fragmented MP4 (spec/08 section 4.3).
        case concatenation(fileExtension: String)
        /// WebVTT pieces become one file.
        case webVTT
    }

    /// Its folder in the working directory. Safe: ids are checked by `MediaID`.
    var folder: String { Self.folder(kind: kind, id: id) }

    static func folder(kind: MediaTrackKind, id: String) -> String {
        switch kind {
        case .video: "video"
        case .audio: "audio-\(id)"
        case .subtitle: "subs-\(id)"
        }
    }
}

/// Consecutive pieces of a track that belong to one period.
struct MediaPart: Codable, Sendable, Equatable {
    var pieces: Int
    /// Seconds from the beginning of the stream.
    var start: Double
}

extension [MediaPart] {
    /// Whether they account for every piece, when read from a file.
    func isValid(for pieces: Int) -> Bool {
        !isEmpty && allSatisfy { (0...pieces).contains($0.pieces) && (0...MediaLimits.duration).contains($0.start) } && reduce(0) { $0 + $1.pieces } == pieces
    }
}

struct PiecePlan: Sendable, Equatable {
    var url: URL
    /// nil: the whole address.
    var range: Range<Int64>?
    /// Name inside the track's folder. Made here, never taken from the manifest.
    var file: String
    /// Seconds; 0 for an initialisation segment.
    var duration: Double
    /// A last piece of a moment's length that may not exist: 404 then means that the track is complete.
    var isOptional = false
}

struct KeyPlan: Sendable, Equatable {
    var url: URL
    /// Name inside `keys/`.
    var file: String
    var size = 16
}

/// Track ids become folder names, so they are made of `a-z 0-9 _ -` only.
enum MediaID {
    static let maximumLength = 64

    static func isValid(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= maximumLength && id.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
        }
    }

    /// Lowercase, everything else replaced by `-`, not longer than allowed with a suffix.
    static func make(_ parts: String?..., taken: inout Set<String>) -> String {
        let text = parts.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "-")
        var slug = ""
        for byte in text.prefix(200).lowercased().utf8 {
            let isPlain = (97...122).contains(byte) || (48...57).contains(byte) || byte == UInt8(ascii: "_")
            if isPlain { slug.unicodeScalars.append(Unicode.Scalar(byte)) } else if !slug.hasSuffix("-"), !slug.isEmpty { slug += "-" }
            if slug.utf8.count >= 48 { break }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = "track" }
        var id = slug
        var number = 2
        while !taken.insert(id).inserted {
            id = "\(slug)-\(number)"
            number += 1
        }
        return id
    }
}

/// Names of copy protection systems, from HLS `KEYFORMAT` values and DASH `schemeIdUri` values.
enum DRMSystem {
    static func name(_ identifier: String) -> String {
        let text = identifier.lowercased()
        if text.contains("com.apple.streamingkeydelivery") || text.contains("94ce86fb-07ff-4f43-adb8-93d2fa968ca2") || text.hasPrefix("skd:") { return "FairPlay" }
        if text.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed") || text.contains("widevine") { return "Widevine" }
        if text.contains("9a04f079-9840-4286-ab92-e65be0885f95") || text.contains("playready") { return "PlayReady" }
        if text.contains("e2719d58-a985-b3c9-781a-b030af78d30e") || text.contains("1077efec-c0b2-4d02-ace3-3c1e52e2fb4b") { return "ClearKey" }
        return "unknown system"
    }
}

extension MediaManifest {
    /// Bitrate times duration for the selected tracks, for the Add sheet. nil when either is unknown.
    public func estimatedBytes(for selection: MediaSelection) -> Int64? {
        guard let duration else { return nil }
        var bitrate = 0.0
        if let id = selection.videoID {
            guard let rate = videoOptions.first(where: { $0.id == id })?.bitrate else { return nil }
            bitrate += Double(rate)
        }
        // For HLS a variant's bitrate includes its sound, and its audio options have none of their own.
        for option in audioOptions where selection.audioIDs.contains(option.id) { bitrate += Double(option.bitrate ?? 0) }
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let bytes = bitrate / 8 * seconds
        return bytes > 0 && bytes < 1e15 ? Int64(bytes) : nil
    }
}
