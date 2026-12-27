import Foundation

/// Parts of the app that are switched off when it is built. With a switch off nothing offers the
/// feature or hints at it.
public enum Features {
    /// HLS and DASH. To turn it on, also give `CoreStack` the real `MediaDownloader`.
    public static let streamingVideo = false
    /// Whether finished downloads are compared with a given SHA-256. The post-processor's checksum
    /// stage does nothing yet, so the fields for one are not shown: set this when it works.
    public static let verifiesChecksums = false
}

extension JobKind {
    public var isStream: Bool { self == .hls || self == .dash }

    /// The kind of stream a link leads to, as far as its path or content type tells. nil for a file.
    public static func stream(url: URL, mimeType: String? = nil) -> JobKind? {
        switch url.pathExtension.lowercased() {
        case "m3u8": return .hls
        case "mpd": return .dash
        default: break
        }
        let type = mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        return switch type {
        case "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl": .hls
        case "application/dash+xml": .dash
        default: nil
        }
    }
}

extension JobError {
    public static var streamingUnavailable: JobError {
        JobError(code: "streamingUnavailable", message: "Streaming video is not available in this version.")
    }
}
