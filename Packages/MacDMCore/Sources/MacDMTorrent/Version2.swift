import CryptoKit
import Foundation
import MacDMModels

/// What a version 2 or hybrid torrent knows beyond version 1 (BEP 52).
struct Version2: Sendable, Equatable {
    /// One for each entry of `Metainfo.files`: the root of the file's tree. nil for padding, links and
    /// empty files.
    var roots: [Hash32?]
    /// For files longer than a piece, by root: the hash of each piece. After a magnet link some are
    /// missing until peers have sent them.
    var layers: [Hash32: [Hash32]]
}

/// The files of a version 2 torrent that have content, and where their pieces and trees are.
struct Version2Map: Sendable {
    struct File: Sendable {
        /// In `Metainfo.files`.
        var index: Int
        var root: Hash32
        var firstPiece: Int
        var pieceCount: Int
        /// Layers above the blocks, of the whole tree and of the part under one piece.
        var height: Int
        var pieceHeight: Int
        /// Whether the piece hashes are stored apart from the root.
        var hasLayer: Bool { pieceCount > 1 }
    }

    let files: [File]
    private let byRoot: [Hash32: [Int]]

    init(_ files: [Metainfo.File], roots: [Hash32?], pieceLength: Int64) {
        let blocks = Int(pieceLength) / PieceGeometry.blockSize
        self.files = zip(files, roots).enumerated().compactMap { index, entry in
            guard let root = entry.1 else { return nil }
            let count = Self.pieceCount(entry.0.length, pieceLength)
            let pieceHeight = count > 1 ? MerkleTree.height(blocks)
                : MerkleTree.height(Self.pieceCount(entry.0.length, Int64(PieceGeometry.blockSize)))
            return File(index: index, root: root, firstPiece: Int(entry.0.offset / pieceLength), pieceCount: count,
                        height: pieceHeight + MerkleTree.height(count), pieceHeight: pieceHeight)
        }
        byRoot = Dictionary(grouping: self.files.indices, by: { [files = self.files] in files[$0].root })
    }

    static func pieceCount(_ length: Int64, _ pieceLength: Int64) -> Int { Int((length + pieceLength - 1) / pieceLength) }

    /// Files with the same content have the same root.
    func files(root: Hash32) -> [File] { (byRoot[root] ?? []).map { files[$0] } }

    /// The file that holds a piece. The piece must be valid.
    func file(ofPiece piece: Int) -> File {
        var (low, high) = (0, files.count)
        while high - low > 1 {
            let middle = (low + high) / 2
            if files[middle].firstPiece <= piece { low = middle } else { high = middle }
        }
        return files[low]
    }
}

/// The `file tree` of an `info` dictionary, in the order of its files. Everything in it is untrusted.
struct FileTree: Sendable {
    struct Entry: Sendable, Equatable {
        var path: [String]
        var length: Int64
        var root: Hash32?
        /// A symbolic link (BEP 47). Never made.
        var isLink: Bool
    }

    /// The most pieces whose hashes fit into a torrent file.
    static let maximumPieces = BencodeDecoder.metainfoLimit / 32

    private(set) var entries: [Entry] = []
    /// One file at the top, named like the torrent.
    let isSingleFile: Bool

    init(_ info: Bencode, name: String, pieceLength: Int64) throws(EngineError) {
        guard let top = info["file tree"]?.dictionaryValue, !top.isEmpty, top[Data()] == nil else { throw .invalidTorrent("file tree") }
        var isSingleFile = false
        if top.count == 1, let (key, value) = top.first, value.dictionaryValue?[Data()] != nil { isSingleFile = try Metainfo.component(key) == name }
        self.isSingleFile = isSingleFile
        try add(top, below: [], bytes: isSingleFile ? 0 : name.utf8.count + 1)
        var total: Int64 = 0
        var pieces = 0
        for entry in entries {
            guard entry.length <= Metainfo.maximumTotal - total else { throw .invalidTorrent("file length") }
            total += entry.length
            pieces += Version2Map.pieceCount(entry.length, pieceLength)
        }
        guard total > 0 else { throw .invalidTorrent("no content") }
        guard pieces <= Self.maximumPieces else { throw .invalidTorrent("too many pieces") }
    }

    /// The depth is limited by the decoder.
    private mutating func add(_ folder: [Data: Bencode], below parent: [String], bytes: Int) throws(EngineError) {
        for (key, value) in folder.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            guard let content = value.dictionaryValue else { throw .invalidTorrent("file tree") }
            let name = try Metainfo.component(key)
            let total = bytes + name.utf8.count
            guard total <= Metainfo.maximumPathBytes else { throw .unsafePath }
            guard let file = content[Data()] else {
                try add(content, below: parent + [name], bytes: total + 1)
                continue
            }
            // A name is a file or a folder, never both.
            guard content.count == 1, file.dictionaryValue != nil else { throw .invalidTorrent("file tree") }
            guard entries.count < Metainfo.maximumFiles else { throw .unsafePath }
            entries.append(try Self.entry(file, parent + [name]))
        }
    }

    private static func entry(_ file: Bencode, _ path: [String]) throws(EngineError) -> Entry {
        guard let length = file["length"]?.integerValue, length >= 0, length <= Metainfo.maximumTotal else { throw .invalidTorrent("file length") }
        let attributes = file["attr"]?.bytesValue ?? Data()
        // Version 2 aligns files by itself; padding here would only hide something.
        guard !attributes.contains(UInt8(ascii: "p")) else { throw .invalidTorrent("padding in the file tree") }
        let isLink = attributes.contains(UInt8(ascii: "l"))
        guard length > 0 else { return Entry(path: path, length: 0, root: nil, isLink: isLink) }
        guard !isLink, let root = file["pieces root"]?.bytesValue.flatMap({ Hash32($0) }) else { throw .invalidTorrent("pieces root") }
        return Entry(path: path, length: length, root: root, isLink: false)
    }

    /// The files as one stream in which each starts at a piece boundary, as in a hybrid torrent. The
    /// gaps are padding.
    func aligned(pieceLength: Int64) -> (files: [Metainfo.File], roots: [Hash32?]) {
        var files: [Metainfo.File] = []
        var roots: [Hash32?] = []
        var offset: Int64 = 0
        for entry in entries {
            let gap = (pieceLength - offset % pieceLength) % pieceLength
            if entry.length > 0, gap > 0 {
                files.append(Metainfo.File(path: [], length: gap, offset: offset, isPadding: true))
                roots.append(nil)
                offset += gap
            }
            files.append(Metainfo.File(path: entry.isLink ? [] : entry.path, length: entry.length, offset: offset, isPadding: entry.isLink))
            roots.append(entry.root)
            offset += entry.length
        }
        return (files, roots)
    }

    /// Finds the roots for the files of the version 1 part, which must be the same ones, in the same
    /// order, at piece boundaries.
    func roots(for files: [Metainfo.File], isSingleFile: Bool, pieceLength: Int64) throws(EngineError) -> [Hash32?] {
        guard !isSingleFile || self.isSingleFile else { throw .hybridMismatch }
        var rest = entries.filter { !$0.isLink }[...]
        var roots: [Hash32?] = []
        for file in files {
            guard !file.isPadding else {
                roots.append(nil)
                continue
            }
            guard let entry = rest.popFirst(), entry.path == file.path, entry.length == file.length,
                  file.length == 0 || file.offset % pieceLength == 0
            else { throw .hybridMismatch }
            roots.append(entry.root)
        }
        guard rest.isEmpty else { throw .hybridMismatch }
        return roots
    }

    /// Checks the `piece layers` against the roots. `isComplete` false: some may be absent.
    static func layers(_ value: Bencode?, _ map: Version2Map, isComplete: Bool) throws(EngineError) -> [Hash32: [Hash32]] {
        guard value == nil || value?.dictionaryValue != nil, value != nil || !isComplete || !map.files.contains(where: \.hasLayer)
        else { throw .invalidTorrent("no piece layers") }
        var result: [Hash32: [Hash32]] = [:]
        for file in map.files where file.hasLayer {
            // Several files can have the same content; each layer is hashed only once.
            if let known = result[file.root] {
                guard known.count == file.pieceCount else { throw .invalidTorrent("piece layers") }
                continue
            }
            guard let bytes = value?.dictionaryValue?[file.root.data] else {
                guard !isComplete else { throw .invalidTorrent("a piece layer is missing") }
                continue
            }
            guard let hashes = bytes.bytesValue.flatMap(Hash32.list), isLayer(hashes, of: file) else { throw .invalidTorrent("piece layers") }
            result[file.root] = hashes
        }
        return result
    }

    static func isLayer(_ hashes: [Hash32], of file: Version2Map.File) -> Bool {
        hashes.count == file.pieceCount && MerkleTree(hashes, base: file.pieceHeight).root == file.root
    }
}

extension InfoHash {
    init(sha1: Bool, sha256: Bool, of rawInfo: Data) {
        self.init(checkedV1: sha1 ? Digest20(sha1: rawInfo) : nil, v2: sha256 ? Data(SHA256.hash(data: rawInfo)) : nil)
    }

    /// As stored in a job. A torrent that is known by its version 2 hash alone has the first 20 bytes of
    /// it in `infoHash`.
    init?(_ state: TorrentState) {
        guard let short = Digest20(hex: state.infoHash) else { return nil }
        guard let full = state.infoHashV2.flatMap({ Hash32(hex: $0) })?.data else {
            self.init(v1: short)
            return
        }
        self.init(v1: Digest20(full.prefix(20)) == short ? nil : short, v2: full)
    }

    var v2Hex: String? { v2.map { $0.map { String(format: "%02x", $0) }.joined() } }
    /// The version 2 hash as peers use it.
    var v2Wire: Digest20? { v2.flatMap { Digest20($0.prefix(20)) } }

    /// Whether this is the same torrent, known at least as well.
    func covers(_ other: InfoHash) -> Bool { (other.v1 == nil || other.v1 == v1) && (other.v2 == nil || other.v2 == v2) }

    /// Whether peers could take one for the other.
    func overlaps(_ other: InfoHash) -> Bool { !Set(wireHashes).isDisjoint(with: other.wireHashes) }

    /// The bare magnet link.
    var magnet: String { v1.map { "magnet:?xt=urn:btih:\($0.hex)" } ?? "magnet:?xt=urn:btmh:1220\(v2Hex ?? "")" }
}

extension Metainfo {
    var isHybrid: Bool { v2 != nil && infoHash.v1 != nil }
    var version2Map: Version2Map? { v2.map { Version2Map(files, roots: $0.roots, pieceLength: pieceLength) } }

    /// Files whose piece hashes are not known yet, one for each root.
    var filesWithoutLayer: [Version2Map.File] {
        guard let v2, let map = version2Map else { return [] }
        var seen: Set<Hash32> = []
        return map.files.filter { $0.hasLayer && v2.layers[$0.root] == nil && seen.insert($0.root).inserted }
    }

    var metaVersion: TorrentMetaVersion { v2 == nil ? .v1 : isHybrid ? .hybrid : .v2 }
}
