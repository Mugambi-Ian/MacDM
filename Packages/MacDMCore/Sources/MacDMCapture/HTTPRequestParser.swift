import Foundation

struct HTTPRequestHead: Sendable, Equatable {
    struct Field: Sendable, Equatable {
        /// Lowercase.
        var name: String
        var value: String
    }

    var method: String
    /// Origin form: starts with `/`, visible ASCII only. Never percent-decoded.
    var target: String
    var fields: [Field]
    /// 0 when absent. `Int.max` when the number is absurd.
    var contentLength: Int

    /// The parser refuses repeats of every header this server acts on, so the first is the only one.
    subscript(name: String) -> String? { fields.first { $0.name == name }?.value }
}

/// Reads exactly one HTTP/1.1 request (spec/07 section 3 item 8). It accepts one spelling of
/// everything and fails on the rest: a request that two parsers could read differently is not
/// worth understanding. Bytes after the declared body are dropped, never read as another request.
struct HTTPRequestParser: Sendable {
    static let maximumRequestLine = 8 * 1024
    static let maximumHeaderBlock = 16 * 1024
    static let maximumHeaders = 64
    static let maximumBody = 256 * 1024

    private enum Phase { case requestLine, headers, body, complete, failed }

    private var phase = Phase.requestLine
    /// The unfinished line.
    private var line: [UInt8] = []
    private var headerBytes = 0
    private var method = ""
    private var target = ""
    private var fields: [HTTPRequestHead.Field] = []

    private(set) var head: HTTPRequestHead?
    private(set) var body = Data()

    var hasFailed: Bool { phase == .failed }
    var isComplete: Bool { phase == .complete }
    /// What this parser holds in memory; bounded whatever is fed to it.
    var bufferedBytes: Int { line.count + headerBytes + body.count }

    mutating func feed(_ data: Data) {
        var rest = data[...]
        while phase == .requestLine || phase == .headers {
            let end = rest.firstIndex(of: Ascii.lf)
            let piece = rest[..<(end ?? rest.endIndex)]
            let limit = phase == .requestLine ? Self.maximumRequestLine : Self.maximumHeaderBlock - headerBytes
            // Includes the line feed when there is one.
            guard line.count + piece.count + (end == nil ? 0 : 1) <= limit, piece.allSatisfy(Ascii.isAllowedInHead)
            else { return fail() }
            line.append(contentsOf: piece)
            guard let end else { return }
            rest = rest[(end + 1)...]
            if phase == .headers { headerBytes += line.count + 1 }
            // CRLF only; a carriage return anywhere else is an attempt to confuse.
            guard line.popLast() == Ascii.cr, !line.contains(Ascii.cr) else { return fail() }
            let accepted = phase == .requestLine ? readRequestLine() : line.isEmpty ? finishHead() : readField()
            guard accepted else { return fail() }
            line.removeAll(keepingCapacity: true)
        }
        guard phase == .body, let head else { return }
        // The caller answers 413 from the head alone, so an oversized body is not kept.
        guard head.contentLength <= Self.maximumBody else { return }
        body.append(contentsOf: rest.prefix(head.contentLength - body.count))
        if body.count == head.contentLength { phase = .complete }
    }

    private mutating func fail() {
        self = HTTPRequestParser()
        phase = .failed
    }

    private mutating func readRequestLine() -> Bool {
        let parts = line.split(separator: Ascii.space, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].elementsEqual("HTTP/1.1".utf8),
              (1...16).contains(parts[0].count), parts[0].allSatisfy({ (0x41...0x5A).contains($0) }),
              parts[1].first == Ascii.slash,
              parts[1].allSatisfy({ (0x21...0x7E).contains($0) && $0 != Ascii.hash })
        else { return false }
        method = String(decoding: parts[0], as: UTF8.self)
        target = String(decoding: parts[1], as: UTF8.self)
        phase = .headers
        return true
    }

    private mutating func readField() -> Bool {
        // A name cannot contain a space, which also refuses folded lines and `Name : value`.
        guard fields.count < Self.maximumHeaders, let colon = line.firstIndex(of: Ascii.colon), colon > 0,
              line[..<colon].allSatisfy(Ascii.isToken) else { return false }
        let name = String(decoding: line[..<colon], as: UTF8.self).lowercased()
        var value = line[(colon + 1)...]
        while let first = value.first, first == Ascii.space || first == Ascii.tab { value.removeFirst() }
        while let last = value.last, last == Ascii.space || last == Ascii.tab { value.removeLast() }
        guard let text = String(validating: value, as: UTF8.self),
              !Self.refused.contains(name),
              !(Self.single.contains(name) && fields.contains { $0.name == name })
        else { return false }
        fields.append(.init(name: name, value: text))
        return true
    }

    private mutating func finishHead() -> Bool {
        var length = 0
        if let text = fields.first(where: { $0.name == "content-length" })?.value {
            guard !text.isEmpty, text.utf8.allSatisfy(Ascii.isDigit) else { return false }
            length = Int(text) ?? .max
        }
        guard length == 0 || method == "POST" else { return false }
        head = HTTPRequestHead(method: method, target: target, fields: fields, contentLength: length)
        phase = .body
        return true
    }

    /// Other ways to frame a body, or to turn the connection into something else.
    private static let refused: Set<String> = ["transfer-encoding", "trailer", "te", "upgrade", "expect"]
    /// Every header the server bases a decision on.
    private static let single: Set<String> = [
        "host", "origin", "authorization", "content-length", "content-type", "sec-fetch-mode", "sec-fetch-site",
        "access-control-request-method", "x-macdm-browser",
    ]
}

enum Ascii {
    static let tab: UInt8 = 9, lf: UInt8 = 10, cr: UInt8 = 13, space: UInt8 = 32
    static let hash = UInt8(ascii: "#"), slash = UInt8(ascii: "/"), colon = UInt8(ascii: ":")

    static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

    static func isAllowedInHead(_ byte: UInt8) -> Bool {
        byte >= 0x20 && byte != 0x7F || byte == tab || byte == cr
    }

    static func isToken(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}
