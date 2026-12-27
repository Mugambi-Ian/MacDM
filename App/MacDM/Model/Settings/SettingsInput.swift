import Foundation
import MacDMModels

/// A number typed into a field: digits with at most one decimal mark, `.` or `,`.
enum DecimalInput {
    /// nil for anything else, including thousands separators, which would be read a thousandfold out.
    static func value(_ text: String, locale: Locale = .current) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.wholeMatch(of: /[0-9]{1,12}([.,][0-9]{0,6})?|[.,][0-9]{1,6}/) != nil else { return nil }
        // "1,500" is fifteen hundred where the comma groups thousands, and one and a half elsewhere.
        if let grouped = trimmed.wholeMatch(of: /[1-9][0-9]{0,2}([.,])[0-9]{3}/),
           String(grouped.1) == locale.groupingSeparator { return nil }
        return Double(trimmed.replacingOccurrences(of: ",", with: "."))
    }

    static func text(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
    }
}

/// A speed limit as the owner edits it: a number and a unit (spec/04 section 4).
struct SpeedInput: Equatable {
    enum Result: Equatable {
        /// The field is empty.
        case none
        case limit(Int64)
        case invalid
    }

    /// 1 TB/s, far above any link and far below overflow.
    static let maximum: Int64 = 1_000_000_000_000

    var text: String
    var unit: SpeedUnit

    /// 0 and below mean no limit. The unit is the larger one only when it loses nothing.
    init(bytesPerSecond: Int64, unit preferred: SpeedUnit? = nil) {
        let value = max(bytesPerSecond, 0)
        unit = preferred ?? (value >= SpeedUnit.megabytes.rawValue && value % 1_000 == 0 ? .megabytes : .kilobytes)
        text = value == 0 ? "" : DecimalInput.text(Double(value) / Double(unit.rawValue))
    }

    var result: Result {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return .none }
        guard let value = DecimalInput.value(text) else { return .invalid }
        // Rounded, not cut off: 1.15 MB/s is 1,150,000 bytes although 1.15 has no exact Double.
        let bytes = (value * Double(unit.rawValue)).rounded()
        guard bytes >= 1, bytes <= Double(Self.maximum) else { return .invalid }
        return .limit(Int64(bytes))
    }
}

/// The smallest file to capture, typed in MiB, so that the default reads "5".
enum MinimumSizeInput {
    static let unit: Int64 = 1_048_576

    static func text(_ bytes: Int64) -> String {
        bytes <= 0 ? "" : DecimalInput.text(Double(bytes) / Double(unit))
    }

    /// Empty or 0: any size. nil: not a size.
    static func bytes(_ text: String) -> Int64? {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return 0 }
        guard let value = DecimalInput.value(text), value <= 1_000_000 else { return nil }
        return Int64((value * Double(unit)).rounded())
    }
}

enum PortInput {
    static let range = 1_024...65_535

    static func port(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.wholeMatch(of: /[0-9]{1,5}/) != nil, let port = Int(trimmed), range.contains(port) else {
            return nil
        }
        return port
    }
}

/// Entries separated by commas, semicolons, or white space.
struct ParsedList: Equatable {
    /// In the form they are stored in, without repeats.
    var entries: [String] = []
    /// As typed.
    var invalid: [String] = []

    init(_ text: String, normalise: (String) -> String?) {
        var seen: Set<String> = []
        for word in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init) {
            if let entry = normalise(word) {
                if seen.insert(entry).inserted { entries.append(entry) }
            } else {
                invalid.append(word)
            }
        }
    }
}

enum SiteInput {
    /// A host name as the clipboard rules and the browser extension compare it: lowercase, ASCII,
    /// no scheme, port, path, or trailing dot. Takes `example.com`, `*.example.com`, or a pasted
    /// web address. nil when there is no host name in it.
    static func host(_ entry: String) -> String? {
        var text = entry.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.utf8.count <= 2_048 else { return nil }
        if text.hasPrefix("*.") { text.removeFirst(2) }
        if !text.contains("://") { text = "http://" + text }
        // A name with a password in it is refused: it would be kept in the settings.
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              url.user() == nil, url.password() == nil,
              var host = url.host(percentEncoded: false)?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if host.contains(":") {
            // IPv6, which the extension compares with its brackets.
            return host.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } ? "[\(host)]" : nil
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let valid = host.utf8.count <= 253 && labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        return valid ? host : nil
    }

    static func parse(_ text: String) -> ParsedList { ParsedList(text, normalise: host) }
}

enum ExtensionInput {
    /// Lowercase without a dot in front, as `Settings.captureExtensions` holds them.
    static func fileExtension(_ entry: String) -> String? {
        var text = entry.lowercased()
        if text.hasPrefix("*") { text.removeFirst() }
        if text.hasPrefix(".") { text.removeFirst() }
        guard text.wholeMatch(of: /[a-z0-9_+\-]{1,16}(\.[a-z0-9_+\-]{1,16})?/) != nil else { return nil }
        return text
    }

    static func parse(_ text: String) -> ParsedList { ParsedList(text, normalise: fileExtension) }
}

enum TokenMask {
    /// A fixed number of dots, so the length says nothing, and the last four to tell tokens apart.
    static func mask(_ token: String) -> String {
        String(repeating: "•", count: 16) + (token.count > 8 ? String(token.suffix(4)) : "")
    }
}
