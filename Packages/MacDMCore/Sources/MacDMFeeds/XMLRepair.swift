import Foundation

/// Turns the bytes of a downloaded document into clean UTF-8 XML without a DOCTYPE, comments, or
/// processing instructions, repairing what feeds commonly get wrong.
enum XMLRepair {
    static func repair(_ data: Data) throws(SafeXML.Failure) -> Data {
        let input = Array(decode(data).utf8)
        guard var index = input.firstIndex(of: UInt8(ascii: "<")) else { throw .empty }
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var sawElement = false

        func matches(_ text: StaticString, at position: Int, ignoringCase: Bool = false) -> Bool {
            text.withUTF8Buffer { wanted in
                guard position + wanted.count <= input.count else { return false }
                for offset in 0..<wanted.count {
                    var byte = input[position + offset]
                    if ignoringCase, byte >= 0x61, byte <= 0x7A { byte -= 0x20 }
                    if byte != wanted[offset] { return false }
                }
                return true
            }
        }
        /// The index just past `terminator`.
        func skip(past terminator: StaticString, from position: Int) throws(SafeXML.Failure) -> Int {
            var position = position
            while position < input.count {
                if matches(terminator, at: position) { return position + terminator.utf8CodeUnitCount }
                position += 1
            }
            throw .malformed(code: 0)
        }
        func copy(_ byte: UInt8) {
            // Control characters are not allowed anywhere in XML 1.0.
            if byte >= 0x20 || byte == 9 || byte == 10 || byte == 13 { output.append(byte) }
        }

        while index < input.count {
            let byte = input[index]
            if byte == UInt8(ascii: "<") {
                if matches("<!--", at: index) {
                    index = try skip(past: "-->", from: index + 4)
                } else if matches("<![CDATA[", at: index) {
                    let end = try skip(past: "]]>", from: index + 9)
                    for position in index..<end { copy(input[position]) }
                    index = end
                } else if matches("<!DOCTYPE", at: index, ignoringCase: true), !sawElement {
                    index = try skipDoctype(input, from: index + 9)
                } else if matches("<!", at: index) {
                    throw .malformed(code: 0)
                } else if matches("<?", at: index) {
                    index = try skip(past: "?>", from: index + 2)
                } else {
                    sawElement = true
                    output.append(byte)
                    index += 1
                }
            } else if byte == UInt8(ascii: "&") {
                index = reference(input, at: index, into: &output)
            } else {
                copy(byte)
                index += 1
            }
        }
        return Data(output)
    }

    /// Skips a document type declaration. It is never read, so nothing it names is fetched; one
    /// that declares entities is refused.
    private static func skipDoctype(_ input: [UInt8], from start: Int) throws(SafeXML.Failure) -> Int {
        var index = start
        var quote: UInt8?
        var subset = 0
        while index < input.count {
            let byte = input[index]
            if let open = quote {
                if byte == open { quote = nil }
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
            } else if byte == UInt8(ascii: "[") {
                subset += 1
            } else if byte == UInt8(ascii: "]") {
                subset -= 1
            } else if byte == UInt8(ascii: "<") {
                if input[index...].starts(with: Array("<!ENTITY".utf8)) { throw .entities }
                if input[index...].starts(with: Array("<!--".utf8)) {
                    var end = index + 4
                    while end < input.count, !input[end...].starts(with: Array("-->".utf8)) { end += 1 }
                    index = end + 2
                }
            } else if byte == UInt8(ascii: ">"), subset <= 0 {
                return index + 1
            }
            index += 1
        }
        throw .malformed(code: 0)
    }

    /// Handles the `&` at `start`: keeps a valid reference, expands an HTML entity, and escapes
    /// anything else.
    private static func reference(_ input: [UInt8], at start: Int, into output: inout [UInt8]) -> Int {
        var end = start + 1
        while end < input.count, end - start <= 12, input[end] != UInt8(ascii: ";") { end += 1 }
        if end < input.count, input[end] == UInt8(ascii: ";") {
            let body = String(decoding: input[(start + 1)..<end], as: UTF8.self)
            if ["amp", "lt", "gt", "quot", "apos"].contains(body) {
                output.append(contentsOf: input[start...end])
                return end + 1
            }
            if body.hasPrefix("#") {
                let digits = body.dropFirst()
                let value = digits.hasPrefix("x") || digits.hasPrefix("X")
                    ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
                if let value {
                    // A reference to a character XML does not allow is dropped.
                    let legal = value == 9 || value == 10 || value == 13 || (0x20...0xD7FF).contains(value)
                        || (0xE000...0xFFFD).contains(value) || (0x10000...0x10FFFF).contains(value)
                    if legal { output.append(contentsOf: Array("&#\(value);".utf8)) }
                    return end + 1
                }
            }
            if let character = htmlEntities[body] {
                output.append(contentsOf: Array(character.utf8))
                return end + 1
            }
        }
        output.append(contentsOf: Array("&amp;".utf8))
        return start + 1
    }

    // MARK: Encoding

    private static func decode(_ data: Data) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return utf8(data.dropFirst(3)) }
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? "" }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? "" }
        if data.starts(with: [0x3C, 0x00]) { return String(data: data, encoding: .utf16LittleEndian) ?? "" }
        if data.starts(with: [0x00, 0x3C]) { return String(data: data, encoding: .utf16BigEndian) ?? "" }
        if let name = declaredEncoding(data), !["utf-8", "utf8", "utf-16"].contains(name) {
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
                return text
            }
        }
        return utf8(data)
    }

    /// UTF-8, or Windows-1252 for a feed that says it is UTF-8 and is not.
    private static func utf8(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        let lossy = String(decoding: data, as: UTF8.self)
        var good = 0, bad = 0
        for scalar in lossy.unicodeScalars where scalar.value >= 0x80 {
            if scalar == "\u{FFFD}" { bad += 1 } else { good += 1 }
        }
        if good >= bad { return lossy }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? lossy
    }

    private static func declaredEncoding(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(200), as: UTF8.self)
        guard let declaration = head.range(of: "<?xml"),
              let end = head.range(of: "?>", range: declaration.upperBound..<head.endIndex),
              let key = head.range(of: "encoding", range: declaration.upperBound..<end.lowerBound) else { return nil }
        let rest = head[key.upperBound..<end.lowerBound].drop { $0 == " " || $0 == "=" }
        guard let quote = rest.first, quote == "\"" || quote == "'" else { return nil }
        return rest.dropFirst().prefix { $0 != quote }.lowercased()
    }

    private static let htmlEntities: [String: String] = [
        "nbsp": "\u{A0}", "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–",
        "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„", "laquo": "«",
        "raquo": "»", "lsaquo": "‹", "rsaquo": "›", "bull": "•", "middot": "·", "deg": "°", "euro": "€",
        "pound": "£", "yen": "¥", "cent": "¢", "sect": "§", "para": "¶", "times": "×", "divide": "÷",
        "plusmn": "±", "frac12": "½", "frac14": "¼", "frac34": "¾", "sup2": "²", "sup3": "³", "shy": "\u{AD}",
        "iexcl": "¡", "iquest": "¿", "prime": "′", "Prime": "″", "dagger": "†", "Dagger": "‡", "larr": "←",
        "rarr": "→", "uarr": "↑", "darr": "↓", "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã",
        "auml": "ä", "aring": "å", "aelig": "æ", "ccedil": "ç", "egrave": "è", "eacute": "é", "ecirc": "ê",
        "euml": "ë", "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï", "ntilde": "ñ", "ograve": "ò",
        "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø", "ugrave": "ù", "uacute": "ú",
        "ucirc": "û", "uuml": "ü", "yacute": "ý", "yuml": "ÿ", "szlig": "ß", "Agrave": "À", "Aacute": "Á",
        "Auml": "Ä", "Aring": "Å", "Ccedil": "Ç", "Eacute": "É", "Egrave": "È", "Ntilde": "Ñ", "Ouml": "Ö",
        "Oslash": "Ø", "Uuml": "Ü",
    ]
}
