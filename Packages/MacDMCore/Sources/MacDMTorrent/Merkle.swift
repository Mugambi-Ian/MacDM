import CryptoKit
import Foundation

/// A SHA-256 value, stored inline because trees hold very many of them.
struct Hash32: Hashable, Sendable {
    private var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0

    /// 32 zero bytes: the leaf for a block after the end of a file.
    static let zero = Hash32()
    private init() {}

    init?(_ bytes: some DataProtocol) {
        guard bytes.count == 32 else { return nil }
        withUnsafeMutableBytes(of: &self) { _ = bytes.copyBytes(to: $0) }
    }

    init(_ digest: SHA256.Digest) {
        digest.withUnsafeBytes { source in withUnsafeMutableBytes(of: &self) { $0.copyMemory(from: source) } }
    }

    init(sha256 data: some DataProtocol) { self.init(SHA256.hash(data: data)) }

    /// 64 hex characters, either case.
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count == 64, digits.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { return nil }
        self.init(stride(from: 0, to: 64, by: 2).compactMap { UInt8(String(decoding: digits[$0...($0 + 1)], as: UTF8.self), radix: 16) })
    }

    var data: Data { withUnsafeBytes(of: self) { Data($0) } }
    var hex: String { data.map { String(format: "%02x", $0) }.joined() }

    static func parent(_ left: Hash32, _ right: Hash32) -> Hash32 {
        withUnsafeBytes(of: (left, right)) { pair in
            var hasher = SHA256()
            hasher.update(bufferPointer: pair)
            return Hash32(hasher.finalize())
        }
    }

    /// Values one after the other. nil when the length is not a multiple of 32.
    static func list(_ data: Data) -> [Hash32]? {
        guard data.count % 32 == 0 else { return nil }
        return stride(from: data.startIndex, to: data.endIndex, by: 32).compactMap { Hash32(data[$0..<($0 + 32)]) }
    }

    static func joined(_ hashes: some Sequence<Hash32>) -> Data {
        var result = Data()
        for hash in hashes { withUnsafeBytes(of: hash) { result.append(contentsOf: $0) } }
        return result
    }
}

/// A binary tree of SHA-256 values (BEP 52). Layer 0 is the bottom. Nodes that only cover what lies
/// behind the end of the file are not stored: they are the same for a whole layer.
struct MerkleTree: Sendable {
    /// Value of a node at a height above the 16 KiB blocks when everything under it is after the end.
    static let paddingHashes: [Hash32] = (0..<63).reduce(into: [.zero]) { list, _ in list.append(.parent(list[list.count - 1], list[list.count - 1])) }

    private let layers: [[Hash32]]
    /// How high the bottom of this tree is above the blocks.
    private let base: Int

    /// `bottom` is not empty. `width`, a power of two, is the size the bottom is filled up to; nil: the
    /// smallest that fits. `base`: the bottom consists of nodes this high above the blocks.
    init(_ bottom: [Hash32], width: Int? = nil, base: Int = 0) {
        let height = Self.height(max(bottom.count, width ?? 1))
        var layers = [bottom]
        for level in 0..<height {
            let below = layers[level]
            let padding = Self.paddingHashes[base + level]
            layers.append(stride(from: 0, to: below.count, by: 2).map { .parent(below[$0], $0 + 1 < below.count ? below[$0 + 1] : padding) })
        }
        self.layers = layers
        self.base = base
    }

    /// Layers above the bottom of a tree with this many leaves: the logarithm, rounded up.
    static func height(_ leaves: Int) -> Int { leaves <= 1 ? 0 : Int.bitWidth - (leaves - 1).leadingZeroBitCount }

    var height: Int { layers.count - 1 }
    var root: Hash32 { layers[height][0] }

    /// The layer must exist.
    func node(layer: Int, _ index: Int) -> Hash32 {
        index < layers[layer].count ? layers[layer][index] : Self.paddingHashes[base + layer]
    }

    /// The leaves for a run of bytes that starts at a block boundary, given in parts of any size.
    static func leaves(_ parts: [Data]) -> [Hash32] {
        let size = PieceGeometry.blockSize
        var result: [Hash32] = []
        var hasher = SHA256()
        var filled = 0
        for part in parts {
            var rest = part[...]
            while !rest.isEmpty {
                let count = min(size - filled, rest.count)
                hasher.update(data: rest.prefix(count))
                rest = rest.dropFirst(count)
                filled += count
                if filled == size {
                    result.append(Hash32(hasher.finalize()))
                    hasher = SHA256()
                    filled = 0
                }
            }
        }
        if filled > 0 { result.append(Hash32(hasher.finalize())) }
        return result
    }
}

/// What the three hash messages have in common: a run of hashes from one layer of a file's tree, and
/// how many layers above it are to be proven.
struct HashRequest: Hashable, Sendable {
    static let encodedLength = 48
    static let maximumLength = 512
    /// Far more than any file needs.
    private static let maximumHeight = 48
    /// Longest list of hashes in a message we accept.
    static let maximumHashes = maximumLength + maximumHeight

    /// `pieces root` of the file.
    var root: Hash32
    /// 0: the blocks.
    var baseLayer: Int
    var index: Int
    var length: Int
    var proofLayers: Int

    init(root: Hash32, baseLayer: Int, index: Int, length: Int, proofLayers: Int) {
        self.root = root
        self.baseLayer = baseLayer
        self.index = index
        self.length = length
        self.proofLayers = proofLayers
    }

    init?(_ data: Data) {
        guard data.count == Self.encodedLength, let root = Hash32(data.prefix(32)) else { return nil }
        self.init(root: root, baseLayer: data.bigEndian(at: 32), index: data.bigEndian(at: 36), length: data.bigEndian(at: 40),
                  proofLayers: data.bigEndian(at: 44))
    }

    var encoded: Data {
        var data = root.data
        for value in [baseLayer, index, length, proofLayers] { data.append(bigEndian: value) }
        return data
    }

    /// The limits that do not depend on the file. Everything below needs them to hold.
    var isWellFormed: Bool {
        length >= 2 && length <= Self.maximumLength && length.nonzeroBitCount == 1 && index % length == 0
            && baseLayer <= Self.maximumHeight && proofLayers <= Self.maximumHeight
    }

    private var ownHeight: Int { MerkleTree.height(length) }
    /// The lowest of the proven layers follow from the requested hashes and are not sent.
    var uncleCount: Int { max(0, proofLayers - (ownHeight - 1)) }
    var hashCount: Int { length + uncleCount }

    /// Position of the uncles, from the lowest up.
    var uncles: [(layer: Int, index: Int)] {
        (0..<uncleCount).map { step in
            let layer = ownHeight + step
            return (baseLayer + layer, (index >> layer) ^ 1)
        }
    }

    /// Whether this can be asked about a file whose tree has `height` layers above the blocks.
    func fits(height: Int) -> Bool {
        isWellFormed && baseLayer < height && index + length <= 1 << (height - baseLayer) && proofLayers < height - baseLayer
    }

    /// The node that these hashes lead to: the caller compares it with the one it knows. nil when
    /// their number is wrong.
    func climb(_ hashes: [Hash32]) -> Hash32? {
        guard isWellFormed, hashes.count == hashCount else { return nil }
        var node = MerkleTree(Array(hashes[..<length])).root
        var position = index / length
        for uncle in hashes[length...] {
            node = position & 1 == 0 ? .parent(node, uncle) : .parent(uncle, node)
            position >>= 1
        }
        return node
    }
}
