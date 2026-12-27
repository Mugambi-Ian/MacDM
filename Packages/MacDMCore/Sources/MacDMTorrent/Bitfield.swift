import Foundation

/// One bit per piece, high bit first, as sent on the wire.
struct Bitfield: Sendable, Equatable {
    let count: Int
    private(set) var bytes: [UInt8]
    /// Number of bits set.
    private(set) var setCount: Int

    init(count: Int, filled: Bool = false) {
        self.count = count
        bytes = [UInt8](repeating: filled ? 0xFF : 0, count: Self.byteCount(count))
        setCount = filled ? count : 0
        if filled, count % 8 != 0 { bytes[bytes.count - 1] = Self.lastByteMask(count) }
    }

    /// nil unless the length is exact and the spare bits are zero.
    init?(count: Int, wire: Data) {
        guard count >= 0, wire.count == Self.byteCount(count) else { return nil }
        let bytes = [UInt8](wire)
        if count % 8 != 0, let last = bytes.last, last & ~Self.lastByteMask(count) != 0 { return nil }
        self.count = count
        self.bytes = bytes
        setCount = bytes.reduce(0) { $0 + $1.nonzeroBitCount }
    }

    static func byteCount(_ count: Int) -> Int { (count + 7) / 8 }
    private static func lastByteMask(_ count: Int) -> UInt8 { UInt8(truncatingIfNeeded: 0xFF00 >> (count % 8)) }

    var data: Data { Data(bytes) }
    var isComplete: Bool { setCount == count }

    /// Reading out of range is false; writing out of range does nothing.
    subscript(index: Int) -> Bool {
        get { index >= 0 && index < count && bytes[index >> 3] & (0x80 >> UInt8(index & 7)) != 0 }
        set {
            guard index >= 0, index < count, self[index] != newValue else { return }
            bytes[index >> 3] ^= 0x80 >> UInt8(index & 7)
            setCount += newValue ? 1 : -1
        }
    }

    var indexes: [Int] {
        var result: [Int] = []
        result.reserveCapacity(setCount)
        for (position, byte) in bytes.enumerated() where byte != 0 {
            for bit in 0..<8 where byte & (0x80 >> UInt8(bit)) != 0 { result.append(position * 8 + bit) }
        }
        return result
    }

    var isEmpty: Bool { setCount == 0 }

    /// The indexes set both here and in `other`, which has the same length, in order.
    func forEachCommon(_ other: Bitfield, _ body: (Int) -> Void) {
        guard count == other.count else { return }
        for index in bytes.indices {
            var both = bytes[index] & other.bytes[index]
            while both != 0 {
                let bit = both.leadingZeroBitCount
                body(index * 8 + bit)
                both &= ~(0x80 >> UInt8(bit))
            }
        }
    }

    func hasAny(in other: Bitfield) -> Bool {
        guard count == other.count else { return false }
        for index in bytes.indices where bytes[index] & other.bytes[index] != 0 { return true }
        return false
    }

    /// Whether some bit is set here and not in `other`, which has the same length.
    func hasAny(notIn other: Bitfield) -> Bool {
        guard count == other.count else { return false }
        for index in bytes.indices where bytes[index] & ~other.bytes[index] != 0 { return true }
        return false
    }
}
