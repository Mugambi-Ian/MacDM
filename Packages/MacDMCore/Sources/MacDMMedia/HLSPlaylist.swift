import Foundation
import MacDMModels

/// Line-based reader for RFC 8216 playlists (spec/08 section 3.1). Pure: no request is made here.
/// Refuses copy protection as soon as it is named.
enum HLSPlaylist: Sendable {
    case master(HLSMaster)
    case media(HLSMedia)

    static func parse(_ document: ManifestDocument) throws(EngineError) -> HLSPlaylist {
        guard document.data.count <= MediaLimits.manifestBytes else { throw .manifestInvalid("the playlist is too long") }
        var parser = HLSParser(base: document.url)
        return try parser.parse(document.data)
    }

    static func isPlaylist(_ data: Data) -> Bool { withoutMark(data).starts(with: Data("#EXTM3U".utf8)) }

    fileprivate static func withoutMark(_ data: Data) -> Data { data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data }
}

struct HLSMaster: Sendable, Equatable {
    var variants: [HLSVariant] = []
    var renditions: [HLSRendition] = []
}

struct HLSVariant: Sendable, Equatable {
    var url: URL
    /// Peak bits per second.
    var bandwidth: Int?
    var averageBandwidth: Int?
    var width: Int?
    var height: Int?
    var frameRate: Double?
    var codecs: [String] = []
    var audioGroup: String?
    var subtitleGroup: String?
}

struct HLSRendition: Sendable, Equatable {
    enum Kind: Sendable { case audio, subtitles }
    var kind: Kind
    var group: String
    var name: String
    var language: String?
    var isDefault: Bool
    var isAutoselect: Bool
    /// nil: this sound is part of the video's own pieces.
    var url: URL?
    var channels: Int?
}

struct HLSMedia: Sendable, Equatable {
    var segments: [HLSSegment] = []
    var mediaSequence = 0
    /// False: the stream is still growing.
    var isEnded = false
    /// Seconds.
    var duration = 0.0
    var gaps = 0

    var isEncrypted: Bool { segments.contains { $0.key != nil || $0.map?.key != nil } }
}

struct HLSSegment: Sendable, Equatable {
    var url: URL
    var range: Range<Int64>?
    var duration: Double
    var sequence: Int
    var key: HLSKey?
    var map: HLSMap?
    var isDiscontinuity: Bool
}

/// `METHOD=AES-128` with a key that the server hands out.
struct HLSKey: Sendable, Hashable {
    var url: URL
    /// 32 hexadecimal digits; nil: the segment's sequence number.
    var iv: String?
}

struct HLSMap: Sendable, Hashable {
    var url: URL
    var range: Range<Int64>?
    /// The key named before it (RFC 8216 section 4.3.2.4), which may not be that of the segments.
    var key: HLSKey?
}

private struct HLSParser {
    let base: URL
    var master = HLSMaster()
    var media = HLSMedia()

    // What the next address line belongs to.
    var variant: [String: String]?
    var segmentDuration: Double?
    var byteRange: (length: Int64, offset: Int64?)?
    var isDiscontinuity = false
    var isGap = false

    var key: HLSKey?
    var map: HLSMap?
    /// End of the previous range, for a range without an offset.
    var previous: (url: URL, end: Int64)?
    var isMaster = false
    var isMedia = false

    init(base: URL) { self.base = base }

    mutating func parse(_ data: Data) throws(EngineError) -> HLSPlaylist {
        guard HLSPlaylist.isPlaylist(data) else { throw .manifestInvalid("it does not begin with #EXTM3U") }
        for bytes in HLSPlaylist.withoutMark(data).split(whereSeparator: { $0 == 10 || $0 == 13 }) {
            let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT") { try tag(line) } else if !line.hasPrefix("#") { try address(line) }
        }
        if isMaster, isMedia { throw .manifestInvalid("it mixes variants and segments") }
        if isMaster {
            guard !master.variants.isEmpty else { throw .manifestInvalid("it has no variants") }
            return .master(master)
        }
        return .media(media)
    }

    // MARK: Tags

    private mutating func tag(_ line: String) throws(EngineError) {
        let colon = line.firstIndex(of: ":")
        let name = colon.map { line[..<$0] } ?? line[...]
        let value = colon.map { line[line.index(after: $0)...] } ?? ""
        switch name {
        case "#EXT-X-STREAM-INF":
            isMaster = true
            variant = Self.attributes(value)
        case "#EXT-X-MEDIA":
            isMaster = true
            try rendition(Self.attributes(value))
        case "#EXT-X-SESSION-KEY":
            isMaster = true
            _ = try readKey(Self.attributes(value))
        case "#EXT-X-I-FRAME-STREAM-INF":
            isMaster = true
        case "#EXTINF":
            isMedia = true
            segmentDuration = try duration(value.prefix { $0 != "," })
        case "#EXT-X-BYTERANGE":
            isMedia = true
            byteRange = try readRange(value)
        case "#EXT-X-KEY":
            isMedia = true
            key = try readKey(Self.attributes(value))
        case "#EXT-X-MAP":
            isMedia = true
            let attributes = Self.attributes(value)
            guard let text = attributes["URI"] else { throw .manifestInvalid("EXT-X-MAP without an address") }
            let url = try resolve(text)
            var range: Range<Int64>?
            if let text = attributes["BYTERANGE"] {
                let (length, offset) = try readRange(text[...])
                range = try bounds(length: length, offset: offset ?? 0)
            }
            map = HLSMap(url: url, range: range, key: key)
        case "#EXT-X-MEDIA-SEQUENCE":
            isMedia = true
            guard media.segments.isEmpty, let number = Self.number(value), number <= Int64(Int32.max) * 1024 else {
                throw .manifestInvalid("EXT-X-MEDIA-SEQUENCE")
            }
            media.mediaSequence = Int(number)
        case "#EXT-X-DISCONTINUITY":
            isMedia = true
            isDiscontinuity = true
        case "#EXT-X-GAP":
            isMedia = true
            isGap = true
        case "#EXT-X-ENDLIST":
            isMedia = true
            media.isEnded = true
        case "#EXT-X-TARGETDURATION", "#EXT-X-PLAYLIST-TYPE":
            isMedia = true
        case "#EXT-X-DEFINE":
            // Addresses built from variables would be wrong without them.
            throw .manifestInvalid("it uses variables")
        default: break
        }
    }

    private mutating func address(_ line: String) throws(EngineError) {
        if let attributes = variant {
            variant = nil
            try addVariant(attributes, line)
            return
        }
        // A bare address without EXTINF is allowed by old players, but it says nothing useful here.
        guard let seconds = segmentDuration else { return }
        let url = try resolve(line)
        var range: Range<Int64>?
        if let (length, offset) = byteRange {
            var start = offset
            if start == nil, let previous, previous.url == url { start = previous.end }
            guard let start else { throw .manifestInvalid("a byte range without a beginning") }
            let found = try bounds(length: length, offset: start)
            range = found
            previous = (url, found.upperBound)
        } else {
            previous = nil
        }
        let sequence = media.mediaSequence + media.segments.count + media.gaps
        if isGap {
            media.gaps += 1
        } else {
            media.segments.append(HLSSegment(url: url, range: range, duration: seconds, sequence: sequence, key: key, map: map,
                                             isDiscontinuity: isDiscontinuity))
            isDiscontinuity = false
        }
        guard media.segments.count + media.gaps <= MediaLimits.pieces else { throw .manifestInvalid("it has too many pieces") }
        media.duration += seconds
        guard media.duration <= MediaLimits.duration else { throw .manifestInvalid("it is too long") }
        segmentDuration = nil
        byteRange = nil
        isGap = false
    }

    private mutating func addVariant(_ attributes: [String: String], _ line: String) throws(EngineError) {
        guard master.variants.count < MediaLimits.options else { throw .manifestInvalid("it has too many variants") }
        let size = attributes["RESOLUTION"]?.lowercased().split(separator: "x").compactMap { Self.dimension($0) } ?? []
        master.variants.append(HLSVariant(
            url: try resolve(line), bandwidth: Self.bitrate(attributes["BANDWIDTH"]), averageBandwidth: Self.bitrate(attributes["AVERAGE-BANDWIDTH"]),
            width: size.count == 2 ? size[0] : nil, height: size.count == 2 ? size[1] : nil,
            frameRate: attributes["FRAME-RATE"].flatMap(Double.init).flatMap { $0 > 0 && $0 < 1000 ? $0 : nil },
            codecs: Self.codecs(attributes["CODECS"]), audioGroup: attributes["AUDIO"], subtitleGroup: attributes["SUBTITLES"]))
    }

    private mutating func rendition(_ attributes: [String: String]) throws(EngineError) {
        let kind: HLSRendition.Kind
        switch attributes["TYPE"] {
        case "AUDIO": kind = .audio
        case "SUBTITLES": kind = .subtitles
        default: return
        }
        guard let group = attributes["GROUP-ID"] else { return }
        guard master.renditions.count < MediaLimits.options else { throw .manifestInvalid("it has too many tracks") }
        let url: URL? = if let text = attributes["URI"] { try resolve(text) } else { nil }
        // Subtitles always have pieces of their own.
        if kind == .subtitles, url == nil { return }
        master.renditions.append(HLSRendition(
            kind: kind, group: group, name: Self.label(attributes["NAME"]) ?? "", language: Self.language(attributes["LANGUAGE"]),
            isDefault: attributes["DEFAULT"] == "YES", isAutoselect: attributes["AUTOSELECT"] == "YES", url: url,
            channels: attributes["CHANNELS"]?.split(separator: "/").first.flatMap { Self.number($0) }.flatMap { (1...64).contains($0) ? Int($0) : nil }))
    }

    /// nil for `METHOD=NONE`. Anything but a plainly served AES-128 key is copy protection.
    private func readKey(_ attributes: [String: String]) throws(EngineError) -> HLSKey? {
        guard let method = attributes["METHOD"] else { throw .manifestInvalid("a key without a method") }
        let format = attributes["KEYFORMAT"]
        if let format, format.lowercased() != "identity" { throw .drmProtected(system: DRMSystem.name(format)) }
        if method == "NONE" { return nil }
        let address = attributes["URI"] ?? ""
        guard method == "AES-128" else {
            let system = DRMSystem.name(address)
            throw .drmProtected(system: system == "unknown system" && method.hasPrefix("SAMPLE-AES") ? "SAMPLE-AES" : system)
        }
        guard !address.isEmpty else { throw .manifestInvalid("a key without an address") }
        guard address.utf8.count <= MediaLimits.addressLength, let url = URL(string: address, relativeTo: base)?.absoluteURL, url.isWebURL else {
            throw .drmProtected(system: DRMSystem.name(address))
        }
        var iv: String?
        if let text = attributes["IV"] {
            guard text.lowercased().hasPrefix("0x"), (1...32).contains(text.count - 2), text.dropFirst(2).utf8.allSatisfy(Self.isHex) else {
                throw .manifestInvalid("a key with an invalid IV")
            }
            iv = String(repeating: "0", count: 34 - text.count) + text.dropFirst(2).lowercased()
        }
        return HLSKey(url: url, iv: iv)
    }

    // MARK: Values

    private func resolve(_ text: String) throws(EngineError) -> URL {
        guard text.utf8.count <= MediaLimits.addressLength, let url = URL(string: text, relativeTo: base)?.absoluteURL else {
            throw .manifestInvalid("an address that cannot be read")
        }
        guard url.isWebURL else { throw .manifestInvalid("an address that is not http or https") }
        return url
    }

    private func duration(_ text: Substring) throws(EngineError) -> Double {
        guard let seconds = Double(text.trimmingCharacters(in: .whitespaces)), seconds >= 0, seconds <= MediaLimits.duration else {
            throw .manifestInvalid("a piece with an invalid duration")
        }
        return seconds
    }

    /// `length[@offset]`.
    private func readRange(_ text: Substring) throws(EngineError) -> (length: Int64, offset: Int64?) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "@", omittingEmptySubsequences: false)
        guard let length = parts.first.flatMap({ Self.number($0) }), parts.count <= 2 else { throw .manifestInvalid("an invalid byte range") }
        guard parts.count == 2 else { return (length, nil) }
        guard let offset = Self.number(parts[1]) else { throw .manifestInvalid("an invalid byte range") }
        return (length, offset)
    }

    private func bounds(length: Int64, offset: Int64) throws(EngineError) -> Range<Int64> {
        let (end, isTooBig) = offset.addingReportingOverflow(length)
        guard length > 0, length <= MediaLimits.pieceBytes, !isTooBig, end < .max else { throw .manifestInvalid("an invalid byte range") }
        return offset..<end
    }

    /// `KEY=value,KEY="quoted, value"`. The first of repeated names counts.
    static func attributes(_ text: some StringProtocol) -> [String: String] {
        var result: [String: String] = [:]
        var rest = Substring(text).utf8[...]
        while let equals = rest.firstIndex(of: UInt8(ascii: "=")) {
            let name = String(Substring(rest[..<equals])).trimmingCharacters(in: .whitespaces)
            rest = rest[rest.index(after: equals)...]
            let value: Substring
            if rest.first == UInt8(ascii: "\"") {
                rest = rest.dropFirst()
                let end = rest.firstIndex(of: UInt8(ascii: "\"")) ?? rest.endIndex
                value = Substring(rest[..<end])
                rest = rest[end...].dropFirst().drop { $0 != UInt8(ascii: ",") }
            } else {
                let end = rest.firstIndex(of: UInt8(ascii: ",")) ?? rest.endIndex
                value = Substring(rest[..<end])
                rest = rest[end...]
            }
            rest = rest.dropFirst()
            if result[name] == nil, result.count < 64 { result[name] = String(value) }
        }
        return result
    }

    static func number(_ text: some StringProtocol) -> Int64? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(text)
    }

    private static func bitrate(_ text: String?) -> Int? {
        text.flatMap { number($0) }.flatMap { $0 > 0 && $0 < 100_000_000_000 ? Int($0) : nil }
    }

    private static func dimension(_ text: Substring) -> Int? { number(text).flatMap { (1...100_000).contains($0) ? Int($0) : nil } }

    private static func codecs(_ text: String?) -> [String] {
        (text ?? "").split(separator: ",").prefix(16).map { String($0.trimmingCharacters(in: .whitespaces).prefix(64)) }.filter { !$0.isEmpty }
    }

    private static func label(_ text: String?) -> String? {
        text.map { String(String.UnicodeScalarView($0.unicodeScalars.filter { $0.properties.generalCategory != .control }).prefix(100)) }
    }

    private static func language(_ text: String?) -> String? {
        guard let text, (1...35).contains(text.utf8.count),
              text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == UInt8(ascii: "-") }) else { return nil }
        return text
    }

    private static func isHex(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte) }
}
