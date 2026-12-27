import Foundation

/// The JSON conventions of spec/02 section 4.3. Every file MacDM writes goes through these coders.
public enum MacDMJSON {
    /// Sorted keys, ISO 8601 dates with milliseconds. `pretty` is for `settings.json` and reports.
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            : [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(string(from: date))
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date")
            }
            return date
        }
        return decoder
    }

    /// `2026-12-27T10:00:00.123Z`. Rounds (never truncates) to the millisecond, so writing a
    /// date that was read back yields the same text.
    public static func string(from date: Date) -> String {
        // The formatter truncates, so aim for the middle of the right millisecond.
        date.roundedToMilliseconds.addingTimeInterval(0.0005).formatted(fractional)
    }

    /// Accepts dates with and without fractional seconds.
    public static func date(from text: String) -> Date? {
        let parsed = (try? fractional.parse(text)) ?? (try? whole.parse(text))
        return parsed?.roundedToMilliseconds
    }

    private static let whole = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}

extension Date {
    /// The nearest millisecond: the precision MacDM stores. Use it for dates that will be compared
    /// with their stored form.
    public var roundedToMilliseconds: Date {
        Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded() / 1000)
    }
}

/// Any JSON value. Used for unknown settings keys and for HyperDM's loosely typed state.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    public var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
    public var intValue: Int64? { if case .int(let value) = self { value } else { nil } }
    public var arrayValue: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    public var objectValue: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
    public subscript(key: String) -> JSONValue? { objectValue?[key] }
}

// MARK: - Decoding helpers

extension KeyedDecodingContainer {
    /// Missing or null: `fallback`. Present with the wrong type: throws.
    func value<T: Decodable>(_ key: Key, or fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }

    /// Overwrites `target` only when the key is present.
    func read<T: Decodable>(_ target: inout T, _ key: Key) throws {
        if let value = try decodeIfPresent(T.self, forKey: key) { target = value }
    }

    func unknownType(_ key: Key, _ value: String) -> DecodingError {
        .dataCorruptedError(forKey: key, in: self, debugDescription: "Unknown type \"\(value)\"")
    }
}
