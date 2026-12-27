import Foundation
import MacDMModels

/// A parsed HyperDM `.meta` file (spec/03 section 4). Segments are sorted by `start` and satisfy
/// every invariant of `Segment.validate`.
public struct HyperDMMeta: Sendable, Equatable {
    public var url: String
    public var total: Int64
    public var etag: String?
    public var lastModified: String?
    /// Absolute final path.
    public var dest: String
    public var segments: [Segment]

    public init(url: String, total: Int64, etag: String?, lastModified: String?, dest: String, segments: [Segment]) {
        self.url = url
        self.total = total
        self.etag = etag
        self.lastModified = lastModified
        self.dest = dest
        self.segments = segments
    }

    /// Never guesses or repairs: anything unexpected throws `HyperDMMetaError`.
    public static func parse(_ data: Data) throws -> HyperDMMeta { fatalError("WP3") }

    /// First 8 hex digits of SHA-256 of the URL: the infix of HyperDM's partial file names.
    public static func hash8(url: String) -> String { fatalError("WP3") }
}

public enum HyperDMMetaError: Error, Sendable, Equatable {
    case tooLarge, badLength, badTag, badString, badSegmentTable, trailingBytes, unknownTotal, invalidSegments
}
