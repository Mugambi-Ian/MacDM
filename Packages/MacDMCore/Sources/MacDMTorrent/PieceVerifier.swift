import CryptoKit
import Foundation

/// Decides whether the bytes of a piece are right. Version 1 compares SHA-1 values; a version 2
/// verifier can check Merkle trees behind the same call.
protocol PieceVerifying: Sendable {
    /// Consecutive parts that together make up the whole piece.
    func isValid(piece: Int, _ parts: [Data]) -> Bool
}

struct SHA1PieceVerifier: PieceVerifying {
    let hashes: [Digest20]

    func isValid(piece: Int, _ parts: [Data]) -> Bool {
        guard hashes.indices.contains(piece) else { return false }
        var hasher = Insecure.SHA1()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize()) == hashes[piece].bytes
    }
}

/// Hashing runs here, on several cores and never on a network queue.
enum HashQueue {
    static let shared = DispatchQueue(label: "local.macdm.torrent.hash", qos: .utility, attributes: .concurrent)
}
