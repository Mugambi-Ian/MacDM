import Foundation
import MacDMModels

/// `state.json` as loose JSON. Licence, token, and paywall values are removed as soon as the text
/// has been parsed, so nothing later can reach them.
struct HyperDMState {
    static let maximumFileSize = 64 << 20
    static let attempts = 4

    var root: [String: JSONValue]

    /// HyperDM may be rewriting the file, so a failed parse is retried up to 3 times, 200 ms apart.
    static func load(_ file: URL, sleep: @Sendable (Duration) async throws -> Void) async throws -> HyperDMState {
        let path = file.path(percentEncoded: false)
        var problem = ImportError.unreadable("The file could not be read.")
        for attempt in 0..<attempts {
            if attempt > 0 { try await sleep(.milliseconds(200)) }
            do {
                let data = try ReadOnlyFile(path: path, followSymbolicLink: true).readAll(limit: maximumFileSize)
                if case .object(let root) = try MacDMJSON.decoder().decode(JSONValue.self, from: data) {
                    return HyperDMState(root: scrubbed(root))
                }
                problem = .unreadable("The file is not in the expected form.")
            } catch let failure as ReadOnlyFile.Failure {
                switch failure.code {
                case ENOENT, ENOTDIR: problem = .notFound
                case EFBIG: throw ImportError.unreadable("The file is too large.")
                default: problem = .unreadable("The file could not be read (error \(failure.code)).")
                }
            } catch is DecodingError {
                // The decoder's own message can quote the file.
                problem = .unreadable("The file is not valid JSON.")
            }
        }
        throw problem
    }

    // MARK: Values that must not travel

    /// Never kept, not even in memory (spec/03 section 2.4).
    static func isForbidden(_ key: String) -> Bool {
        let key = key.lowercased()
        return key.hasPrefix("license") || key.hasPrefix("licence") || key.contains("token") || key.contains("secret")
            || key == "usage" || key == "sales"
    }

    private static func scrubbed(_ object: [String: JSONValue]) -> [String: JSONValue] {
        object.filter { !isForbidden($0.key) }.mapValues(scrubbed)
    }

    private static func scrubbed(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object): .object(scrubbed(object))
        case .array(let array): .array(array.map(scrubbed))
        default: value
        }
    }

    /// For the unmapped file, which is not a secret store: passwords, cookies, and the like are
    /// dropped, and so are credentials inside URLs.
    static func withoutCredentials(_ value: JSONValue) -> JSONValue {
        let sensitive = ["password", "passwd", "passphrase", "cookie", "authorization", "credential", "access_key",
                         "accesskey", "api_key", "apikey", "private_key", "privatekey"]
        switch value {
        case .object(let object):
            return .object(object.filter { entry in !sensitive.contains { entry.key.lowercased().contains($0) } }
                .mapValues(withoutCredentials))
        case .array(let array): return .array(array.map(withoutCredentials))
        case .string(let text):
            guard text.contains("@"), text.contains("://"), let url = URL(string: text) else { return value }
            let (clean, authorization) = url.separatingUserInfo()
            return authorization == nil ? value : .string(clean.absoluteString)
        default: return value
        }
    }

    /// Keeps the shape and the field names but no text.
    static func shape(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object): .object(object.mapValues(shape))
        case .array(let array): .array(array.map(shape))
        case .string: .string("<text removed>")
        default: value
        }
    }
}

/// Reads optional, loosely typed fields and remembers which had an unexpected type.
struct LenientObject {
    let fields: [String: JSONValue]
    private(set) var mismatched: [String] = []

    init(_ fields: [String: JSONValue]) { self.fields = fields }

    mutating func string(_ key: String) -> String? { read(key, \.stringValue) }
    mutating func bool(_ key: String) -> Bool? { read(key, \.boolValue) }
    mutating func integer(_ key: String) -> Int64? { read(key, \.intValue) }
    mutating func array(_ key: String) -> [JSONValue]? { read(key, \.arrayValue) }
    /// nil when empty.
    mutating func text(_ key: String) -> String? {
        guard let text = string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private mutating func read<T>(_ key: String, _ convert: (JSONValue) -> T?) -> T? {
        guard let value = fields[key], value != .null else { return nil }
        guard let result = convert(value) else {
            mismatched.append(key)
            return nil
        }
        return result
    }
}

extension JSONValue {
    /// Null, or an empty string, list, or object.
    var isBlank: Bool {
        switch self {
        case .null: true
        case .string(let text): text.isEmpty
        case .array(let items): items.isEmpty
        case .object(let members): members.isEmpty
        default: false
        }
    }
}

extension String {
    /// Safe to send as a header value: no line breaks or other control characters.
    var isSafeHeaderValue: Bool { unicodeScalars.allSatisfy { $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F) } }

    /// Swift compares strings by canonical equivalence; URLs must match byte for byte.
    func isIdentical(to other: String) -> Bool { utf8.elementsEqual(other.utf8) }

    var isAbsolutePath: Bool { hasPrefix("/") && !utf8.contains(0) }

    /// `~/x` spelled out, without a trailing slash; nil unless the result is absolute.
    var asAbsoluteDirectory: String? {
        var path = self == "~" || hasPrefix("~/") ? NSHomeDirectory() + dropFirst() : self
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.isAbsolutePath ? path : nil
    }

    /// One path component that stays in its directory.
    var isPlainFileName: Bool { !isEmpty && self != "." && self != ".." && !contains("/") && !utf8.contains(0) }
}
