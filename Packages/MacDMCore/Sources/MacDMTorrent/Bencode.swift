import Foundation

/// A bencoded value (BEP 3). Keys and strings are bytes, not text.
package enum Bencode: Sendable, Equatable {
    case integer(Int64)
    case bytes(Data)
    case list([Bencode])
    case dictionary([Data: Bencode])

    package static func string(_ text: String) -> Bencode { .bytes(Data(text.utf8)) }
    /// A dictionary with text keys.
    package static func object(_ values: [String: Bencode]) -> Bencode {
        .dictionary(Dictionary(uniqueKeysWithValues: values.map { (Data($0.key.utf8), $0.value) }))
    }

    package var integerValue: Int64? { if case .integer(let value) = self { value } else { nil } }
    package var bytesValue: Data? { if case .bytes(let value) = self { value } else { nil } }
    package var listValue: [Bencode]? { if case .list(let value) = self { value } else { nil } }
    package var dictionaryValue: [Data: Bencode]? { if case .dictionary(let value) = self { value } else { nil } }
    /// Strict UTF-8.
    package var stringValue: String? { bytesValue.flatMap { String(bytes: $0, encoding: .utf8) } }
    package subscript(key: String) -> Bencode? { dictionaryValue?[Data(key.utf8)] }

    // MARK: Encoding

    package func encoded() -> Data {
        var output = Data()
        write(to: &output)
        return output
    }

    private func write(to output: inout Data) {
        switch self {
        case .integer(let value):
            output.append(contentsOf: "i\(value)e".utf8)
        case .bytes(let value):
            output.append(contentsOf: "\(value.count):".utf8)
            output.append(value)
        case .list(let values):
            output.append(UInt8(ascii: "l"))
            for value in values { value.write(to: &output) }
            output.append(UInt8(ascii: "e"))
        case .dictionary(let values):
            output.append(UInt8(ascii: "d"))
            for (key, value) in values.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                Bencode.bytes(key).write(to: &output)
                value.write(to: &output)
            }
            output.append(UInt8(ascii: "e"))
        }
    }
}

package enum BencodeError: Error, Equatable {
    case tooLarge, tooDeep, tooManyValues, truncated, trailingData
    case invalidInteger, invalidLength, invalidKey, duplicateKey, unexpectedByte
    case notADictionary
}

/// Strict decoder for untrusted input: bounded size, depth, and number of values.
package struct BencodeDecoder {
    static let metainfoLimit = 10 * 1024 * 1024
    /// Of our own copy: an `info` dictionary of that size with the trackers and web seeds around it.
    static let storedLimit = metainfoLimit + 2 * 1024 * 1024
    package static let messageLimit = 64 * 1024
    static let maximumDepth = 100
    /// Many tiny values take far more memory than their encoding.
    static let maximumValues = 2_000_000

    private let input: [UInt8]
    private var position = 0
    private var valuesLeft = BencodeDecoder.maximumValues

    private init(_ data: Data, limit: Int) throws(BencodeError) {
        guard data.count <= limit else { throw .tooLarge }
        input = [UInt8](data)
    }

    /// The whole input must be one value.
    package static func decode(_ data: Data, limit: Int = messageLimit) throws(BencodeError) -> Bencode {
        var decoder = try BencodeDecoder(data, limit: limit)
        let value = try decoder.value(depth: 1)
        guard decoder.position == decoder.input.count else { throw .trailingData }
        return value
    }

    /// One value at the start of the input, and how many bytes it takes: for messages that carry raw
    /// data after a dictionary (BEP 9).
    static func decodePrefix(_ data: Data, limit: Int = messageLimit) throws(BencodeError) -> (value: Bencode, length: Int) {
        var decoder = try BencodeDecoder(data, limit: limit)
        let value = try decoder.value(depth: 1)
        return (value, decoder.position)
    }

    /// A dictionary, with the position of each value's encoding: the info-hash is computed over the
    /// bytes as received, never over a re-encoding.
    static func decodeDictionary(_ data: Data, limit: Int) throws(BencodeError) -> (values: [Data: Bencode], ranges: [Data: Range<Int>]) {
        var decoder = try BencodeDecoder(data, limit: limit)
        guard decoder.input.first == UInt8(ascii: "d") else { throw .notADictionary }
        decoder.position = 1
        var ranges: [Data: Range<Int>] = [:]
        let values = try decoder.entries(depth: 1) { ranges[$0] = $1 }
        guard decoder.position == decoder.input.count else { throw .trailingData }
        return (values, ranges)
    }

    private func peek() throws(BencodeError) -> UInt8 {
        guard position < input.count else { throw .truncated }
        return input[position]
    }

    private mutating func value(depth: Int) throws(BencodeError) -> Bencode {
        guard depth <= Self.maximumDepth else { throw .tooDeep }
        guard valuesLeft > 0 else { throw .tooManyValues }
        valuesLeft -= 1
        switch try peek() {
        case UInt8(ascii: "i"):
            position += 1
            return .integer(try integer())
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .bytes(try string())
        case UInt8(ascii: "l"):
            position += 1
            var values: [Bencode] = []
            while try peek() != UInt8(ascii: "e") { values.append(try value(depth: depth + 1)) }
            position += 1
            return .list(values)
        case UInt8(ascii: "d"):
            position += 1
            return .dictionary(try entries(depth: depth) { _, _ in })
        default:
            throw .unexpectedByte
        }
    }

    /// After the `d`, up to and including the `e`. Unsorted keys are accepted, repeated ones are not.
    private mutating func entries(depth: Int, _ found: (Data, Range<Int>) -> Void) throws(BencodeError) -> [Data: Bencode] {
        var values: [Data: Bencode] = [:]
        while try peek() != UInt8(ascii: "e") {
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(try peek()) else { throw .invalidKey }
            let key = try string()
            let start = position
            let item = try value(depth: depth + 1)
            guard values.updateValue(item, forKey: key) == nil else { throw .duplicateKey }
            found(key, start..<position)
        }
        position += 1
        return values
    }

    /// Digits, an optional sign, and the closing `e`. No leading zeros, no `-0`.
    private mutating func integer() throws(BencodeError) -> Int64 {
        let start = position
        while try peek() != UInt8(ascii: "e") {
            position += 1
            guard position - start <= 20 else { throw .invalidInteger }
        }
        let text = input[start..<position]
        position += 1
        let digits = text.first == UInt8(ascii: "-") ? text.dropFirst() : text
        guard let first = digits.first, digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              first != UInt8(ascii: "0") || text.count == 1,
              let value = Int64(String(decoding: text, as: UTF8.self))
        else { throw .invalidInteger }
        return value
    }

    private mutating func string() throws(BencodeError) -> Data {
        let start = position
        var length = 0
        while try peek() != UInt8(ascii: ":") {
            let byte = input[position]
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte), position - start < 9 else { throw .invalidLength }
            // At most 9 digits, so this cannot overflow.
            length = length * 10 + Int(byte - UInt8(ascii: "0"))
            position += 1
        }
        let digits = position - start
        guard digits == 1 || input[start] != UInt8(ascii: "0") else { throw .invalidLength }
        position += 1
        guard length <= input.count - position else { throw .truncated }
        defer { position += length }
        return Data(input[position..<(position + length)])
    }
}
