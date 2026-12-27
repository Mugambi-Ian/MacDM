import Foundation
import MacDMModels
import zlib

/// Ranges of addresses, merged and sorted. Read from the P2P text format (`name:1.2.3.4-1.2.3.9`), from
/// the DAT format (`001.002.003.004 - 001.002.003.009 , 100 , name`), from lines with a network (`1.2.3.0/24`) or an address, or from gzip of either.
struct IPBlocklist: Sendable {
    static let maximumRanges = 500_000
    static let maximumFile = 64 << 20
    static let maximumText = 128 << 20

    /// First and last addresses at the same index. No range touches the next.
    private struct Table<Address: FixedWidthInteger & UnsignedInteger & Sendable>: Sendable {
        var starts: [Address] = []
        var ends: [Address] = []

        init(_ ranges: consuming [(Address, Address)] = []) {
            ranges.sort { $0.0 < $1.0 }
            for (start, end) in ranges {
                if let last = ends.last, last == .max || start <= last + 1 {
                    if end > last { ends[ends.count - 1] = end }
                } else {
                    starts.append(start)
                    ends.append(end)
                }
            }
        }

        func contains(_ address: Address) -> Bool {
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= address { low = middle + 1 } else { high = middle }
            }
            return low > 0 && address <= ends[low - 1]
        }
    }

    private let v4: Table<UInt32>
    private let v6: Table<UInt128>
    /// As in the file.
    let rangeCount: Int
    let ignoredLines: Int
    /// After merging.
    var tableSize: Int { v4.starts.count + v6.starts.count }

    func contains(_ address: PeerAddress) -> Bool {
        address.isIPv6 ? v6.contains(address.ip.reduce(0) { $0 << 8 | UInt128($1) }) : v4.contains(address.ip.reduce(0) { $0 << 8 | UInt32($1) })
    }

    init(_ file: Data) throws(BlocklistError) {
        guard file.count <= Self.maximumFile else { throw .tooLarge }
        let text = file.starts(with: [0x1F, 0x8B]) ? try Self.gunzip(file, limit: Self.maximumText) : file
        var four: [(UInt32, UInt32)] = []
        var six: [(UInt128, UInt128)] = []
        var ignored = 0
        var isTooLong = false
        text.withUnsafeBytes { bytes in
            var start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            while start < bytes.count {
                var end = start
                while end < bytes.count, bytes[end] != 10, bytes[end] != 13 { end += 1 }
                switch Self.line(bytes, start, end) {
                case .four(let first, let last): four.append((first, last))
                case .six(let first, let last): six.append((first, last))
                case .nothing: break
                case .unknown: ignored += 1
                }
                guard four.count + six.count <= Self.maximumRanges else { return isTooLong = true }
                start = end + 1
            }
        }
        guard !isTooLong else { throw .tooManyRanges }
        rangeCount = four.count + six.count
        guard rangeCount > 0 else { throw .noRanges }
        ignoredLines = ignored
        v4 = Table(four)
        v6 = Table(six)
    }

    // MARK: Lines

    private enum Line { case four(UInt32, UInt32), six(UInt128, UInt128), nothing, unknown }
    private enum Address { case four(UInt32), six(UInt128) }

    private static func line(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Line {
        let (start, end) = trim(bytes, start, end)
        guard start < end, bytes[start] != UInt8(ascii: "#"), bytes[start] != UInt8(ascii: ";"),
              !(bytes[start] == UInt8(ascii: "/") && end - start > 1 && bytes[start + 1] == UInt8(ascii: "/"))
        else { return .nothing }
        guard end - start <= 1_024 else { return .unknown }
        if let range = ranked(bytes, start, end) { return range }
        // The name in front may contain anything.
        if let dash = last(UInt8(ascii: "-"), bytes, start, end), let to = address(bytes, dash + 1, end), let from = named(bytes, start, dash) {
            switch (from, to) {
            case (.four(let a), .four(let b)) where a <= b: return .four(a, b)
            case (.six(let a), .six(let b)) where a <= b: return .six(a, b)
            default: return .unknown
            }
        }
        if let slash = last(UInt8(ascii: "/"), bytes, start, end), let address = named(bytes, start, slash), let length = number(bytes, slash + 1, end) {
            switch address {
            case .four(let a) where length <= 32:
                let rest = length == 0 ? UInt32.max : (1 << (32 - UInt32(length))) - 1
                return .four(a & ~rest, a | rest)
            // Of a network inside ::ffff:0:0/96 the last 32 bits are IPv4.
            case .four(let a) where (96...128).contains(length) && isMapped(bytes, start, slash):
                let rest = length == 96 ? UInt32.max : (1 << (128 - UInt32(length))) - 1
                return .four(a & ~rest, a | rest)
            case .six(let a) where length <= 128:
                let rest = length == 0 ? UInt128.max : (1 << (128 - UInt128(length))) - 1
                return .six(a & ~rest, a | rest)
            default: return .unknown
            }
        }
        switch address(bytes, start, end) {
        case .four(let a): return .four(a, a)
        case .six(let a): return .six(a, a)
        case nil: return .unknown
        }
    }

    /// A line of the DAT format: a range, a level, and a name that may contain anything. nil if it is none.
    /// From level 128 on the addresses are allowed.
    private static func ranked(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Line? {
        guard let comma = (start..<end).first(where: { bytes[$0] == UInt8(ascii: ",") }),
              let dash = last(UInt8(ascii: "-"), bytes, start, comma),
              let from = address(bytes, start, dash), let to = address(bytes, dash + 1, comma)
        else { return nil }
        let next = (comma + 1..<end).first { bytes[$0] == UInt8(ascii: ",") } ?? end
        if let level = number(bytes, comma + 1, next), level > 127 { return .nothing }
        switch (from, to) {
        case (.four(let a), .four(let b)) where a <= b: return .four(a, b)
        case (.six(let a), .six(let b)) where a <= b: return .six(a, b)
        default: return .unknown
        }
    }

    private static func trim(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> (Int, Int) {
        var (start, end) = (start, end)
        while start < end, bytes[start] == 32 || bytes[start] == 9 { start += 1 }
        while start < end, bytes[end - 1] == 32 || bytes[end - 1] == 9 { end -= 1 }
        return (start, end)
    }

    private static func last(_ byte: UInt8, _ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Int? {
        var index = end - 1
        while index >= start {
            if bytes[index] == byte { return index }
            index -= 1
        }
        return nil
    }

    private static func number(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Int? {
        let (start, end) = trim(bytes, start, end)
        guard start < end, end - start <= 3 else { return nil }
        var value = 0
        for index in start..<end {
            guard bytes[index] >= 48, bytes[index] <= 57 else { return nil }
            value = value * 10 + Int(bytes[index] - 48)
        }
        return value
    }

    /// The address at the end, after the name and a colon.
    private static func named(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Address? {
        if let colon = last(UInt8(ascii: ":"), bytes, start, end) {
            if let four = four(bytes, colon + 1, end) { return .four(four) }
        } else {
            return four(bytes, start, end).map(Address.four)
        }
        return longestSix(bytes, start, end)
    }

    /// The longest text that is an IPv6 address. None is longer than this.
    private static func longestSix(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Address? {
        var from = max(start, end - 48)
        while from < end {
            if from == start || bytes[from - 1] == UInt8(ascii: ":"), let six = six(bytes, from, end) { return six }
            from += 1
        }
        return nil
    }

    /// An IPv4 address that is written as an IPv6 address.
    private static func isMapped(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Bool {
        if case .four? = longestSix(bytes, start, end) { true } else { false }
    }

    private static func address(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Address? {
        four(bytes, start, end).map(Address.four) ?? six(bytes, start, end)
    }

    /// With or without zeros in front, which are common in these files and never mean octal there.
    private static func four(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> UInt32? {
        let (start, end) = trim(bytes, start, end)
        guard end - start >= 7, end - start <= 15 else { return nil }
        var result: UInt32 = 0, part: UInt32 = 0
        var digits = 0, dots = 0
        for index in start..<end {
            let byte = bytes[index]
            if byte == UInt8(ascii: ".") {
                guard digits > 0, dots < 3 else { return nil }
                result = result << 8 | part
                (part, digits, dots) = (0, 0, dots + 1)
            } else {
                guard byte >= 48, byte <= 57, digits < 3 else { return nil }
                part = part * 10 + UInt32(byte - 48)
                guard part <= 255 else { return nil }
                digits += 1
            }
        }
        return dots == 3 && digits > 0 ? result << 8 | part : nil
    }

    private static func six(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Address? {
        let (start, end) = trim(bytes, start, end)
        guard end - start >= 2, end - start <= 45 else { return nil }
        let text = [UInt8](bytes[start..<end])
        guard text.allSatisfy({ $0 == 58 || $0 == 46 || isxdigit(Int32($0)) != 0 }) else { return nil }
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(decoding: text, as: UTF8.self), &address) == 1 else { return nil }
        let value = withUnsafeBytes(of: address) { $0.reduce(UInt128(0)) { $0 << 8 | UInt128($1) } }
        // An IPv4 address in the clothes of IPv6 is one.
        return value >> 32 == 0xFFFF ? .four(UInt32(truncatingIfNeeded: value)) : .six(value)
    }

    // MARK: gzip

    /// All members of the file. What would be larger than `limit` is refused before it takes up memory.
    static func gunzip(_ file: Data, limit: Int) throws(BlocklistError) -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw .damaged }
        defer { inflateEnd(&stream) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 256 << 10)
        let failure: BlocklistError? = file.withUnsafeBytes { input in
            guard let base = input.bindMemory(to: UInt8.self).baseAddress else { return .damaged }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            while true {
                let (status, count) = buffer.withUnsafeMutableBufferPointer { target in
                    stream.next_out = target.baseAddress
                    stream.avail_out = uInt(target.count)
                    let status = inflate(&stream, Z_NO_FLUSH)
                    return (status, target.count - Int(stream.avail_out))
                }
                guard output.count + count <= limit else { return .tooLarge }
                output.append(contentsOf: buffer[..<count])
                switch status {
                case Z_OK where count > 0 || stream.avail_in > 0: continue
                case Z_STREAM_END:
                    // Zeros may follow, or another member.
                    while stream.avail_in > 0, stream.next_in.pointee == 0 {
                        stream.next_in += 1
                        stream.avail_in -= 1
                    }
                    if stream.avail_in == 0 { return nil }
                    guard inflateReset(&stream) == Z_OK else { return .damaged }
                default: return .damaged
                }
            }
        }
        if let failure { throw failure }
        return output
    }
}
