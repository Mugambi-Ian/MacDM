import CryptoKit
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

    static let maximumFileSize = 1 << 20
    static let maximumStringLength = 64 << 10
    static let maximumSegments = 4096
    private static let segmentLength = 24

    /// Never guesses or repairs: anything unexpected throws `HyperDMMetaError`.
    public static func parse(_ data: Data) throws -> HyperDMMeta {
        guard data.count <= maximumFileSize else { throw HyperDMMetaError.tooLarge }
        var reader = Reader(bytes: [UInt8](data))

        let url = try reader.string()
        let total = try reader.option { try $0.integer(orThrow: .badLength) }
        let etag = try reader.option { try $0.string() }
        let lastModified = try reader.option { try $0.string() }
        let dest = try reader.string()

        let count = try reader.integer(orThrow: .badSegmentTable)
        guard count <= UInt64(maximumSegments) else { throw HyperDMMetaError.badSegmentTable }
        // At most 4096 * 24, so this cannot overflow.
        let tableLength = Int(count) * segmentLength
        guard reader.remaining >= tableLength else { throw HyperDMMetaError.badSegmentTable }
        guard reader.remaining == tableLength else { throw HyperDMMetaError.trailingBytes }

        var segments: [Segment] = []
        segments.reserveCapacity(Int(count))
        for _ in 0..<count {
            let start = try reader.offset(), end = try reader.offset(), cursor = try reader.offset()
            segments.append(Segment(start: start, end: end, cursor: cursor))
        }
        guard let total else { throw HyperDMMetaError.unknownTotal }
        guard let signedTotal = Int64(exactly: total) else { throw HyperDMMetaError.invalidSegments }

        // `end` breaks ties so that an empty segment sorts before the one that begins at the same place.
        segments.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        do {
            try Segment.validate(segments, total: signedTotal)
        } catch {
            throw HyperDMMetaError.invalidSegments
        }
        return HyperDMMeta(url: url, total: signedTotal, etag: etag, lastModified: lastModified, dest: dest, segments: segments)
    }

    /// First 8 hex digits of SHA-256 of the URL: the infix of HyperDM's partial file names.
    public static func hash8(url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).prefix(4).map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }

    /// Bytes HyperDM claims to have. Cannot overflow once the segments have been validated.
    var recordedBytes: Int64 { segments.reduce(0) { $0 + $1.received } }

    /// Reads the little-endian encoding front to back. Every read is bounds-checked.
    private struct Reader {
        let bytes: [UInt8]
        var position = 0
        var remaining: Int { bytes.count - position }

        mutating func integer(orThrow error: HyperDMMetaError) throws -> UInt64 {
            guard remaining >= 8 else { throw error }
            var value: UInt64 = 0
            for index in 0..<8 { value |= UInt64(bytes[position + index]) << UInt64(index * 8) }
            position += 8
            return value
        }

        /// A file offset, which must fit in `Int64`.
        mutating func offset() throws -> Int64 {
            guard let value = Int64(exactly: try integer(orThrow: .badSegmentTable)) else { throw HyperDMMetaError.invalidSegments }
            return value
        }

        mutating func string() throws -> String {
            let length = try integer(orThrow: .badLength)
            guard length <= UInt64(HyperDMMeta.maximumStringLength), length <= UInt64(remaining) else { throw HyperDMMetaError.badLength }
            let end = position + Int(length)
            guard let text = String(validating: bytes[position..<end], as: UTF8.self) else { throw HyperDMMetaError.badString }
            position = end
            return text
        }

        mutating func option<T>(_ read: (inout Reader) throws -> T) throws -> T? {
            guard remaining >= 1 else { throw HyperDMMetaError.badLength }
            let tag = bytes[position]
            position += 1
            switch tag {
            case 0: return nil
            case 1: return try read(&self)
            default: throw HyperDMMetaError.badTag
            }
        }
    }
}

public enum HyperDMMetaError: Error, Sendable, Equatable {
    case tooLarge, badLength, badTag, badString, badSegmentTable, trailingBytes, unknownTotal, invalidSegments
}
