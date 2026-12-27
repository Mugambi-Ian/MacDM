import CryptoKit
import Foundation

enum PieceCheck: Sendable, Equatable {
    /// `node` is set when only the SHA-1 value of a hybrid torrent could be compared: the root of the
    /// piece's tree, to be compared later.
    case valid(node: Hash32?)
    /// The hashes of its blocks, when each of them can be proven right or wrong.
    case wrong(leaves: [Hash32]?)
    /// The SHA-1 value of a hybrid torrent does not fit, and its tree is not known yet: the root of what
    /// arrived, which may still turn out to be what the tree wants.
    case unmatched(node: Hash32)
    /// Right by one of the two hash sets of a hybrid torrent and wrong by the other.
    case disagreement
}

/// Decides whether the bytes of a piece are right: SHA-1 values (version 1), Merkle trees
/// (version 2), or both (hybrid).
protocol PieceVerifying: Sendable {
    /// Consecutive parts that together make up the whole piece, without padding.
    func check(piece: Int, _ parts: [Data]) -> PieceCheck
}

extension PieceVerifying {
    func isValid(piece: Int, _ parts: [Data]) -> Bool { if case .valid = check(piece: piece, parts) { true } else { false } }
}

struct SHA1PieceVerifier: PieceVerifying {
    let hashes: [Digest20]

    func check(piece: Int, _ parts: [Data]) -> PieceCheck { matches(piece, parts, padding: 0) ? .valid(node: nil) : .wrong(leaves: nil) }

    /// `padding`: zeros that belong to the piece but are never sent or stored.
    func matches(_ piece: Int, _ parts: [Data], padding: Int) -> Bool {
        guard hashes.indices.contains(piece) else { return false }
        var hasher = Insecure.SHA1()
        for part in parts { hasher.update(data: part) }
        if padding > 0 { hasher.update(data: Data(count: padding)) }
        return Data(hasher.finalize()) == hashes[piece].bytes
    }
}

/// For version 2 and hybrid torrents.
struct MerklePieceVerifier: PieceVerifying {
    private let geometry: PieceGeometry
    private let map: Version2Map
    private let layers: [Hash32: [Hash32]]
    /// nil: no version 1 part.
    private let v1: SHA1PieceVerifier?

    init(_ metainfo: Metainfo, _ v2: Version2, _ map: Version2Map, _ geometry: PieceGeometry) {
        self.geometry = geometry
        self.map = map
        layers = v2.layers
        v1 = metainfo.isHybrid ? SHA1PieceVerifier(hashes: metainfo.pieceHashes) : nil
    }

    /// Root of the tree over one piece. nil while unknown.
    func expected(_ piece: Int) -> Hash32? {
        guard geometry.isValid(piece) else { return nil }
        let file = map.file(ofPiece: piece)
        return file.hasLayer ? layers[file.root]?[piece - file.firstPiece] : file.root
    }

    func check(piece: Int, _ parts: [Data]) -> PieceCheck {
        guard geometry.isValid(piece), parts.reduce(0, { $0 + $1.count }) == geometry.size(of: piece) else { return .wrong(leaves: nil) }
        let leaves = MerkleTree.leaves(parts)
        let node = MerkleTree(leaves, width: 1 << map.file(ofPiece: piece).pieceHeight).root
        let expected = expected(piece)
        let isRight = expected == node
        guard let v1 else { return isRight ? .valid(node: nil) : .wrong(leaves: expected == nil ? nil : leaves) }
        let isRightByV1 = v1.matches(piece, parts, padding: geometry.fullSize(of: piece) - geometry.size(of: piece))
        guard expected != nil else { return isRightByV1 ? .valid(node: node) : .unmatched(node: node) }
        return switch (isRight, isRightByV1) {
        case (true, true): .valid(node: nil)
        case (false, false): .wrong(leaves: leaves)
        default: .disagreement
        }
    }
}

/// Hashing runs here and never on a network queue. The class lets it have all the fast cores.
enum HashQueue {
    static let shared = DispatchQueue(label: "local.macdm.torrent.hash", qos: .userInitiated, attributes: .concurrent)

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in shared.async { continuation.resume(returning: work()) } }
    }
}
