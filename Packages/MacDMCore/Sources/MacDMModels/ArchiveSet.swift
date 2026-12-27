import CryptoKit
import Foundation

/// Recognises the volumes of multi-part archives by name (spec/09 section 5.1).
public enum ArchiveSet {
    public enum Style: String, Codable, Sendable, CaseIterable {
        case partNRar = "partN.rar"
        case rNN = "rNN"
        case sevenZipNNN = "7z.NNN"
        case zipNNN = "zip.NNN"
        case zNN = "zNN"
        /// Needs joining; never extracted automatically.
        case genericSplit = "NNN"

        public var firstIndex: Int { self == .rNN ? 0 : 1 }
    }

    /// Index of the `.zip` that closes a `.z01`, `.z02`... set: its number cannot be known by name.
    public static let lastIndex = Int.max

    /// `base` keeps its case, and includes `.7z` or `.zip` for those `.NNN` styles. A lone
    /// `x.rar` or `x.zip` is also returned, since by name it may belong to a set; see `setID`.
    public static func identify(fileName: String) -> (base: String, index: Int, style: Style)? {
        guard let (stem, ext) = cut(fileName) else { return nil }
        switch ext {
        case "rar":
            if let (base, part) = cut(stem), part.hasPrefix("part"), part.utf8.count <= 8,
               part.dropFirst(4).isASCIIDigits, let index = Int(part.dropFirst(4)) {
                return (base, index, .partNRar)
            }
            return (stem, 0, .rNN)
        case "zip":
            return (stem, lastIndex, .zNN)
        default:
            break
        }
        let digits = ext.dropFirst()
        if ext.hasPrefix("r"), (2...3).contains(digits.utf8.count), digits.isASCIIDigits, let number = Int(digits) {
            return (stem, number + 1, .rNN)
        }
        if ext.hasPrefix("z"), digits.utf8.count == 2, digits.isASCIIDigits, let number = Int(digits) {
            return (stem, number, .zNN)
        }
        if ext.utf8.count == 3, ext.isASCIIDigits, let number = Int(ext) {
            switch cut(stem)?.ext {
            case "7z": return (stem, number, .sevenZipNNN)
            case "zip": return (stem, number, .zipNNN)
            default: return (stem, number, .genericSplit)
            }
        }
        return nil
    }

    /// The set id for a file, or nil when it is not part of a set. A lone `.rar` or `.zip` belongs
    /// to a set only if `siblings` (other names bound for the same folder) holds another member.
    public static func setID(fileName: String, directory: String, siblings: some Sequence<String>) -> String? {
        guard let member = identify(fileName: fileName) else { return nil }
        let isAmbiguous = (member.style == .rNN && member.index == 0) || member.index == lastIndex
        if isAmbiguous {
            let hasPartner = siblings.contains { name in
                guard let other = identify(fileName: name) else { return false }
                return other.style == member.style && other.index != member.index
                    && other.base.lowercased() == member.base.lowercased()
            }
            guard hasPartner else { return nil }
        }
        return setID(directory: directory, base: member.base, style: member.style)
    }

    /// First 16 hex digits of SHA-256 of `lowercase(directory + "/" + base + ":" + style)`.
    public static func setID(directory: String, base: String, style: Style) -> String {
        let key = "\(directory)/\(base):\(style.rawValue)".lowercased()
        return SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Splits at the last dot; both sides must be non-empty. The extension is lowercased.
    private static func cut(_ name: String) -> (stem: String, ext: String)? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = name[name.index(after: dot)...]
        return ext.isEmpty ? nil : (String(name[..<dot]), ext.lowercased())
    }
}
