import Foundation
import Synchronization

/// Node ids bound to the node's address (BEP 42), so that nobody can choose a place in the DHT.
extension NodeID {
    /// An id for a node that others see at `address`. `random`: the last byte; its low 3 bits also go
    /// into the checksum.
    static func secure(for address: PeerAddress, random byte: UInt8 = .random(in: .min ... .max)) -> NodeID {
        var bytes = [UInt8](NodeID.random().bytes)
        let sum = checksum(address, byte)
        bytes[0] = UInt8(sum >> 24)
        bytes[1] = UInt8(sum >> 16 & 0xFF)
        bytes[2] = UInt8(sum >> 8 & 0xF8) | bytes[2] & 0x07
        bytes[19] = byte
        return NodeID(bytes) ?? .random()
    }

    /// Whether the first 21 bits fit the address. Always on a local network, where nodes cannot know
    /// how others see them.
    func isValid(for address: PeerAddress) -> Bool {
        if address.isLocal { return true }
        let bytes = [UInt8](bytes)
        let sum = Self.checksum(address, bytes[19])
        return bytes[0] == UInt8(sum >> 24) && bytes[1] == UInt8(sum >> 16 & 0xFF) && bytes[2] & 0xF8 == UInt8(sum >> 8 & 0xF8)
    }

    private static func checksum(_ address: PeerAddress, _ random: UInt8) -> UInt32 {
        let mask: [UInt8] = address.isIPv6 ? [0x01, 0x03, 0x07, 0x0F, 0x1F, 0x3F, 0x7F, 0xFF] : [0x03, 0x0F, 0x3F, 0xFF]
        var bytes = zip(address.ip, mask).map(&)
        bytes[0] |= (random & 0x07) << 5
        return CRC32C.checksum(bytes)
    }
}

extension DHTContact {
    var isSecure: Bool { id.isValid(for: address) }
}

/// What other nodes say our address is. A single one may lie, so the majority of the last 10 decides,
/// each host having one vote.
struct AddressVote: Sendable {
    static let voters = 10

    private var votes: [(voter: PeerAddress, ip: Data)] = []

    /// Returns our address, without a port, once more than half of 10 nodes agree.
    mutating func add(_ address: PeerAddress, from voter: PeerAddress) -> PeerAddress? {
        // How a neighbour on our own network sees us says nothing.
        guard address.isIPv6 == voter.isIPv6, !address.isLocal, PeerAddress(ip: address.ip, port: 1)?.isUsablePeer == true else { return nil }
        votes.removeAll { $0.voter == voter.banKey }
        votes.append((voter.banKey, address.ip))
        if votes.count > Self.voters { votes.removeFirst() }
        guard votes.count == Self.voters else { return nil }
        let counts = Dictionary(votes.map { ($0.ip, 1) }, uniquingKeysWith: +)
        guard let best = counts.max(by: { $0.value < $1.value }), best.value > Self.voters / 2 else { return nil }
        return PeerAddress(ip: best.key, port: 0)
    }
}

/// Our addresses as the internet sees them, once known. Shared by the DHT, which finds them, and the
/// sessions, which order their attempts by them.
final class ExternalAddresses: Sendable {
    private let known = Mutex<[DHTFamily: PeerAddress]>([:])

    subscript(family: DHTFamily) -> PeerAddress? {
        get { known.withLock { $0[family] } }
        set { known.withLock { $0[family] = newValue } }
    }

    /// nil while our own address is not known, and for peers on the local network.
    func priority(of peer: PeerAddress, port: UInt16) -> UInt32? {
        guard !peer.isLocal, let own = self[peer.isIPv6 ? .ipv6 : .ipv4], let own = PeerAddress(ip: own.ip, port: port) else { return nil }
        return PeerPriority.of(own, peer)
    }
}
