import CryptoKit
import Foundation

/// The pieces a peer may have while it is choked, so that it has something to trade (BEP 6). Made
/// from its address, so that it cannot get other ones by connecting again.
enum AllowedFast {
    /// k in BEP 6. A peer with this many pieces needs no help any more.
    static let count = 10

    /// In the order of BEP 6. Empty for IPv6, for which the standard defines no set.
    /// `infoHash`: the one this connection was made for.
    static func pieces(for peer: PeerAddress, infoHash: Digest20, pieceCount: Int, count: Int = AllowedFast.count) -> [Int] {
        guard !peer.isIPv6, peer.ip.count == 4, pieceCount > 0 else { return [] }
        guard pieceCount > count else { return Array(0..<pieceCount) }
        var value = peer.ip.prefix(3) + Data([0]) + infoHash.bytes
        var result: [Int] = []
        while result.count < count {
            value = Data(Insecure.SHA1.hash(data: value))
            for word in 0..<5 where result.count < count {
                let piece = value.bigEndian(at: word * 4) % pieceCount
                if !result.contains(piece) { result.append(piece) }
            }
        }
        return result
    }
}
