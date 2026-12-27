import Foundation

/// Just enough of a magnet link to know it is one and which torrent it names.
enum MagnetLink {
    /// Below the XML reader's limit for an attribute, so that a link it cut short is refused.
    static let maximumBytes = 8 * 1024 - 1

    /// nil unless it is a `magnet:` link with a usable `urn:btih:` or `urn:btmh:`.
    static func parse(_ text: String) -> (url: URL, infoHash: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maximumBytes, trimmed.lowercased().hasPrefix("magnet:?"),
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let url = URL(string: trimmed),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        var version2: String?
        for item in items where item.name.lowercased() == "xt" {
            guard let value = item.value?.lowercased() else { continue }
            if value.hasPrefix("urn:btih:"), let hash = infoHash(String(value.dropFirst(9))) { return (url, hash) }
            if value.hasPrefix("urn:btmh:1220") {
                let hex = String(value.dropFirst(13))
                if hex.count == 64, hex.allSatisfy(\.isHexDigit), hex.allSatisfy(\.isASCII) { version2 = hex }
            }
        }
        return version2.map { (url, $0) }
    }

    /// 40 hex or 32 base32 characters, as 40 lowercase hex.
    static func infoHash(_ text: String) -> String? {
        let value = text.lowercased()
        if value.utf8.count == 40 {
            return value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? value : nil
        }
        guard value.utf8.count == 32 else { return nil }
        var buffer: UInt32 = 0
        var bits = 0
        var hex = ""
        for byte in value.utf8 {
            let digit: UInt32
            switch byte {
            case 97...122: digit = UInt32(byte - 97)
            case 50...55: digit = UInt32(byte - 50) + 26
            default: return nil
            }
            buffer = (buffer << 5 | digit) & 0xFFFF
            bits += 5
            while bits >= 8 {
                bits -= 8
                let octet = (buffer >> UInt32(bits)) & 0xFF
                if octet < 16 { hex += "0" }
                hex += String(octet, radix: 16)
            }
        }
        return hex.count == 40 ? hex : nil
    }
}
