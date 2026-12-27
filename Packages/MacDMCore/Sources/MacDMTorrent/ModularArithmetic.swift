/// An unsigned number of 768 bits, least significant limb first.
struct UInt768: Equatable, Sendable {
    static let byteCount = 96
    static let limbCount = 12

    fileprivate(set) var limbs = InlineArray<12, UInt64>(repeating: 0)

    init(_ value: UInt64 = 0) { limbs[0] = value }

    /// Big-endian, at most 96 bytes.
    init?(bigEndian bytes: some BidirectionalCollection<UInt8>) {
        guard bytes.count <= Self.byteCount else { return nil }
        for (index, byte) in bytes.reversed().enumerated() { limbs[index / 8] |= UInt64(byte) << UInt64(index % 8 * 8) }
    }

    /// 96 bytes, big-endian, with leading zeros.
    var bigEndian: [UInt8] {
        (0..<Self.byteCount).reversed().map { UInt8(truncatingIfNeeded: limbs[$0 / 8] >> UInt64($0 % 8 * 8)) }
    }

    static func == (a: UInt768, b: UInt768) -> Bool {
        for index in 0..<limbCount where a.limbs[index] != b.limbs[index] { return false }
        return true
    }

    static func < (a: UInt768, b: UInt768) -> Bool {
        for index in (0..<limbCount).reversed() where a.limbs[index] != b.limbs[index] { return a.limbs[index] < b.limbs[index] }
        return false
    }

    /// Wraps around; true when it did.
    fileprivate mutating func subtract(_ other: UInt768) -> Bool {
        var borrow = false
        for index in 0..<Self.limbCount {
            let (first, a) = limbs[index].subtractingReportingOverflow(other.limbs[index])
            let (second, b) = first.subtractingReportingOverflow(borrow ? 1 : 0)
            limbs[index] = second
            borrow = a || b
        }
        return borrow
    }

    /// Wraps around; true when the top bit was lost.
    fileprivate mutating func double() -> Bool {
        var carry: UInt64 = 0
        for index in 0..<Self.limbCount {
            let next = limbs[index] >> 63
            limbs[index] = limbs[index] << 1 | carry
            carry = next
        }
        return carry == 1
    }
}

/// Exponentiation modulo an odd 768-bit number, by Montgomery multiplication.
///
/// The time it takes depends on the exponent. That is fine for its only use, key exchange for
/// obfuscation with an exponent used once (spec/13 section 15.6).
struct MontgomeryField: Sendable {
    let modulus: UInt768
    /// -1 / modulus, modulo 2^64.
    private let inverse: UInt64
    /// 2^768 and 2^1536 modulo the modulus.
    private let one: UInt768
    private let square: UInt768

    /// nil unless the modulus is odd and more than 1.
    init?(modulus: UInt768) {
        guard modulus.limbs[0] & 1 == 1, modulus != UInt768(1) else { return nil }
        self.modulus = modulus
        // Newton's method: each step doubles the number of correct bits, starting from 3.
        var inverse = modulus.limbs[0]
        for _ in 0..<5 { inverse = inverse &* (2 &- modulus.limbs[0] &* inverse) }
        self.inverse = 0 &- inverse

        func doubled(_ value: UInt768) -> UInt768 {
            var value = value
            for _ in 0..<768 {
                let overflowed = value.double()
                if overflowed || !(value < modulus) { _ = value.subtract(modulus) }
            }
            return value
        }
        one = doubled(UInt768(1))
        square = doubled(one)
    }

    /// `base` to the power of `exponent` (big-endian), modulo the modulus.
    func power(_ base: UInt768, _ exponent: some Sequence<UInt8>) -> UInt768 {
        let base = multiply(base, square)
        var result = one
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = multiply(result, result)
                if byte >> UInt8(bit) & 1 == 1 { result = multiply(result, base) }
            }
        }
        return multiply(result, UInt768(1))
    }

    /// a * b / 2^768 modulo the modulus. One factor may be any 768-bit number, the other is reduced.
    private func multiply(_ a: UInt768, _ b: UInt768) -> UInt768 {
        /// x * y + z + carry, which always fits in 128 bits.
        @inline(__always) func step(_ x: UInt64, _ y: UInt64, _ z: UInt64, _ carry: inout UInt64) -> UInt64 {
            let product = x.multipliedFullWidth(by: y)
            let (first, a) = product.low.addingReportingOverflow(z)
            let (second, b) = first.addingReportingOverflow(carry)
            carry = product.high &+ (a ? 1 : 0) &+ (b ? 1 : 0)
            return second
        }
        let count = UInt768.limbCount
        var result = UInt768()
        // The two limbs above `result`. The running value stays below twice the modulus.
        var top: UInt64 = 0
        for i in 0..<count {
            var carry: UInt64 = 0
            for j in 0..<count { result.limbs[j] = step(a.limbs[j], b.limbs[i], result.limbs[j], &carry) }
            let (sum, overflowed) = top.addingReportingOverflow(carry)

            let factor = result.limbs[0] &* inverse
            carry = 0
            _ = step(factor, modulus.limbs[0], result.limbs[0], &carry)
            for j in 1..<count { result.limbs[j - 1] = step(factor, modulus.limbs[j], result.limbs[j], &carry) }
            let (last, overflowedAgain) = sum.addingReportingOverflow(carry)
            result.limbs[count - 1] = last
            top = (overflowed ? 1 : 0) &+ (overflowedAgain ? 1 : 0)
        }
        if top != 0 || !(result < modulus) { _ = result.subtract(modulus) }
        return result
    }
}
