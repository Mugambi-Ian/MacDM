import Foundation

/// Canonical peer priority (BEP 40): both ends of a possible connection come to the same number, so
/// everybody prefers the same connections and nobody can choose its place in our order.
enum PeerPriority {
    /// Higher is better. nil when the addresses are of different families.
    static func of(_ one: PeerAddress, _ other: PeerAddress) -> UInt32? {
        guard one.ip.count == other.ip.count else { return nil }
        guard one.ip != other.ip else {
            let ports = [one.port, other.port].sorted()
            return CRC32C.checksum(ports.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
        }
        let mask = mask(sharedBytes: zip(one.ip, other.ip).prefix { $0 == $1 }.count, isIPv6: one.isIPv6)
        let parts = [one, other].map { zip($0.ip, mask).map(&) }.sorted { $0.lexicographicallyPrecedes($1) }
        return CRC32C.checksum(parts.joined())
    }

    /// One network counts little: of the bytes after the first 2 (6 for IPv6), only every other bit
    /// counts, unless the addresses agree up to there.
    private static func mask(sharedBytes: Int, isIPv6: Bool) -> [UInt8] {
        let length = isIPv6 ? 16 : 4
        let first = isIPv6 ? 6 : 2
        let whole = sharedBytes < first ? first : min(sharedBytes + 1, length)
        return (0..<length).map { $0 < whole ? 0xFF : 0x55 }
    }
}
