import Foundation

/// A place in the DHT's 160-bit space: a node id, or an info-hash as nodes see it.
struct NodeID: Hashable, Comparable, Sendable {
    static let byteCount = 20

    private let high: UInt64
    private let middle: UInt64
    private let low: UInt32

    init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == Self.byteCount else { return nil }
        var words: (UInt64, UInt64, UInt32) = (0, 0, 0)
        for (index, byte) in bytes.enumerated() {
            switch index {
            case ..<8: words.0 = words.0 << 8 | UInt64(byte)
            case ..<16: words.1 = words.1 << 8 | UInt64(byte)
            default: words.2 = words.2 << 8 | UInt32(byte)
            }
        }
        (high, middle, low) = words
    }

    init(_ digest: Digest20) { self = NodeID(digest.bytes)! }  // A digest is 20 bytes by construction.

    private init(_ high: UInt64, _ middle: UInt64, _ low: UInt32) { (self.high, self.middle, self.low) = (high, middle, low) }

    static func random() -> NodeID { NodeID(.random(in: .min ... .max), .random(in: .min ... .max), .random(in: .min ... .max)) }

    /// A random id that shares exactly `count` leading bits with this one. `count` is below 160.
    func random(sharing count: Int) -> NodeID {
        var mask = [UInt8](Self.random().bytes)
        for bit in 0..<min(count, 159) { mask[bit / 8] &= ~(0x80 >> UInt8(bit % 8)) }
        mask[min(count, 159) / 8] |= 0x80 >> UInt8(min(count, 159) % 8)
        return NodeID(mask).map { distance(to: $0) } ?? self
    }

    var bytes: Data {
        var data = Data(capacity: Self.byteCount)
        withUnsafeBytes(of: high.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: middle.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: low.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    /// The XOR metric.
    func distance(to other: NodeID) -> NodeID { NodeID(high ^ other.high, middle ^ other.middle, low ^ other.low) }

    /// Leading bits in common, 0 to 160.
    func sharedBits(with other: NodeID) -> Int {
        let distance = distance(to: other)
        if distance.high != 0 { return distance.high.leadingZeroBitCount }
        if distance.middle != 0 { return 64 + distance.middle.leadingZeroBitCount }
        return 128 + distance.low.leadingZeroBitCount
    }

    static func < (a: NodeID, b: NodeID) -> Bool { (a.high, a.middle, a.low) < (b.high, b.middle, b.low) }
}

/// A node somebody told us about, or one that has spoken to us.
struct DHTContact: Hashable, Sendable {
    var id: NodeID
    var address: PeerAddress
}

/// The IPv4 and IPv6 networks are separate (BEP 32), each with its own table. Everything that
/// depends on the address size asks here.
enum DHTFamily: Sendable, Hashable, CaseIterable {
    case ipv4, ipv6

    private var addressLength: Int { self == .ipv4 ? 4 : 16 }
    var peerLength: Int { addressLength + 2 }
    var contactLength: Int { NodeID.byteCount + peerLength }
    /// The key for contacts in messages and in `dht.dat`.
    var contactsKey: String { self == .ipv4 ? "nodes" : "nodes6" }
    /// In the `want` list of a query.
    var wantName: String { self == .ipv4 ? "n4" : "n6" }
    /// The key for our node id in `dht.dat`.
    var idKey: String { self == .ipv4 ? "id" : "id6" }

    static func of(_ address: PeerAddress) -> DHTFamily { address.isIPv6 ? .ipv6 : .ipv4 }

    func contains(_ address: PeerAddress) -> Bool { address.ip.count == addressLength }

    func encode(_ contacts: [DHTContact]) -> Data {
        contacts.reduce(into: Data()) { $0.append($1.id.bytes + $1.address.compactForm) }
    }

    /// Empty when the length is wrong: then none of it can be trusted to be aligned.
    func contacts(_ data: Data, limit: Int) -> [DHTContact] {
        guard data.count % contactLength == 0 else { return [] }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: contactLength).prefix(limit).compactMap { start in
            let split = start + NodeID.byteCount
            guard let id = NodeID(bytes[start..<split]), let address = PeerAddress(compact: bytes[split..<(start + contactLength)]),
                  contains(address)
            else { return nil }
            return DHTContact(id: id, address: address)
        }
    }
}

extension PeerAddress {
    /// 6 or 18 bytes: address and port. nil for port 0.
    init?(compact bytes: some BidirectionalCollection<UInt8>) {
        guard bytes.count == 6 || bytes.count == 18 else { return nil }
        let port = bytes.suffix(2).reduce(UInt16(0)) { $0 << 8 | UInt16($1) }
        guard port != 0 else { return nil }
        self.init(ip: Data(bytes.dropLast(2)), port: port)
    }

    var compactForm: Data { ip + Data([UInt8(port >> 8), UInt8(port & 0xFF)]) }

    /// Reachable only from this Mac or its own network.
    var isLocal: Bool {
        let bytes = [UInt8](ip)
        if isLoopback { return true }
        guard bytes.count >= 4 else { return false }
        if isIPv6 { return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) }
        switch (bytes[0], bytes[1]) {
        case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): return true
        default: return false
        }
    }

    /// Whether an address may pass between us and `other`. A stranger on the internet must not point
    /// us at devices on the owner's network, nor learn about them.
    func maySpread(with other: PeerAddress) -> Bool { !isLocal || other.isLocal }
}
