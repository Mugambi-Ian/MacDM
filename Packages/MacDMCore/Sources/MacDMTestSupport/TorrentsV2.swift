import CryptoKit
import Foundation

// Version 2 and hybrid torrents (BEP 52). Like the rest of the test support this has its own encoder;
// `Tools/bep52/bep52.py` is checked against it, and both against MacDMTorrent.

extension TorrentFixture {
    public enum Version: Sendable { case v2, hybrid }

    /// `files` in any order; a single file at the top that is named like the torrent makes a
    /// single-file torrent. `pieces`: replaces the version 1 piece hashes, for torrents that contradict
    /// themselves.
    public static func version2(_ name: String, _ files: [File], _ version: Version = .v2, pieceLength: Int = 256 * 1024,
                                trackers: [[String]] = [], isPrivate: Bool = false, pieces: Data? = nil) -> TorrentFixture {
        let sorted = files.sorted { a, b in
            for (x, y) in zip(a.path, b.path) where x != y { return x.utf8.lexicographicallyPrecedes(y.utf8) }
            return a.path.count < b.path.count
        }
        let isSingle = files.count == 1 && files[0].path == [name]

        // The stream, in which every file starts at a piece.
        var stream: [File] = []
        var offset: Int64 = 0
        for file in sorted {
            let gap = (Int64(pieceLength) - offset % Int64(pieceLength)) % Int64(pieceLength)
            if gap > 0, file.content.size > 0 {
                stream.append(File([".pad", String(gap)], size: gap, isPadding: true))
                offset += gap
            }
            stream.append(file)
            offset += file.content.size
        }

        var layers: [(root: Data, hashes: Data)] = []
        let root = Folder()
        for file in sorted {
            var entry = "d6:lengthi\(file.content.size)e".data
            if file.content.size > 0 {
                let tree = TestMerkleTree(file.content)
                entry += "11:pieces root32:".data + tree.root
                if file.content.size > pieceLength, !layers.contains(where: { $0.root == tree.root }) {
                    let count = Int((file.content.size + Int64(pieceLength) - 1) / Int64(pieceLength))
                    let height = (pieceLength / TestMerkleTree.block).trailingZeroBitCount
                    layers.append((tree.root, tree.layers[height].prefix(count).reduce(Data(), +)))
                }
            }
            root.add(file.path[...], entry + "e".data)
        }

        var info = "d9:file tree".data + root.encoded
        if version == .hybrid {
            if isSingle {
                info += "6:lengthi\(offset)e".data
            } else {
                info = "d9:file tree".data + root.encoded + "5:filesl".data
                for file in stream {
                    info += "d".data + (file.isPadding ? "4:attr1:p".data : Data()) + "6:lengthi\(file.content.size)e4:pathl".data
                        + file.path.reduce(Data()) { $0 + text($1) } + "ee".data
                }
                info += "e".data
            }
        }
        info += "12:meta versioni2e4:name".data + text(name) + "12:piece lengthi\(pieceLength)e".data
        if version == .hybrid {
            let hashes = pieces ?? stride(from: Int64(0), to: offset, by: pieceLength).reduce(into: Data()) { result, start in
                result.append(contentsOf: Insecure.SHA1.hash(data: data(stream, start, Int(min(Int64(pieceLength), offset - start)))))
            }
            info += "6:pieces\(hashes.count):".data + hashes
        }
        if isPrivate { info += "7:privatei1e".data }
        info += "e".data

        var metainfo = "d".data
        if let first = trackers.first?.first {
            metainfo += "8:announce".data + text(first) + "13:announce-listl".data
            for tier in trackers { metainfo += "l".data + tier.reduce(Data()) { $0 + text($1) } + "e".data }
            metainfo += "e".data
        }
        metainfo += "4:info".data + info + "12:piece layersd".data
        for layer in layers.sorted(by: { $0.root.lexicographicallyPrecedes($1.root) }) { metainfo += "32:".data + layer.root + "\(layer.hashes.count):".data + layer.hashes }
        metainfo += "ee".data

        let v2 = Data(SHA256.hash(data: info))
        return TorrentFixture(name: name, files: stream, isSingleFile: isSingle, pieceLength: pieceLength, info: info, metainfo: metainfo,
                              infoHash: version == .hybrid ? Data(Insecure.SHA1.hash(data: info)) : v2.prefix(20), infoHashV2: v2)
    }

    public var infoHashV2Hex: String { (infoHashV2 ?? Data()).map { String(format: "%02x", $0) }.joined() }
    /// Without padding.
    public var contentLength: Int64 { files.reduce(0) { $0 + ($1.isPadding ? 0 : $1.content.size) } }

    private final class Folder {
        private var folders: [String: Folder] = [:]
        private var files: [String: Data] = [:]

        func add(_ path: ArraySlice<String>, _ entry: Data) {
            guard let name = path.first else { return }
            guard path.count > 1 else { return files[name] = "d0:".data + entry + "e".data }
            let folder = folders[name] ?? Folder()
            folders[name] = folder
            folder.add(path.dropFirst(), entry)
        }

        var encoded: Data {
            let entries = files.merging(folders.mapValues(\.encoded)) { first, _ in first }
            return "d".data + entries.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.reduce(Data()) { $0 + text($1.key) + $1.value } + "e".data
        }
    }
}

/// The tree of one file, with every zero leaf in place.
public struct TestMerkleTree: Sendable {
    public static let block = 16 * 1024
    /// Blocks first.
    public let layers: [[Data]]
    public var root: Data { layers[layers.count - 1][0] }

    public init(_ content: RangeContent) {
        self.init(stride(from: Int64(0), to: content.size, by: Self.block).map { content.data($0..<min(content.size, $0 + Int64(Self.block))) })
    }

    public init(_ blocks: [Data]) {
        var leaves = blocks.map { Data(SHA256.hash(data: $0)) }
        while leaves.count.nonzeroBitCount != 1 { leaves.append(Data(count: 32)) }
        var layers = [leaves]
        while layers[layers.count - 1].count > 1 {
            let below = layers[layers.count - 1]
            layers.append(stride(from: 0, to: below.count, by: 2).map { Data(SHA256.hash(data: below[$0] + below[$0 + 1])) })
        }
        self.layers = layers
    }

    /// The answer to a hash request: the hashes asked for, then the uncles that do not follow from them.
    public func answer(layer: Int, index: Int, length: Int, proofLayers: Int) -> Data {
        var result = layers[layer][index..<(index + length)].reduce(Data(), +)
        var (level, position, width) = (layer, index, length)
        for _ in 0..<proofLayers {
            level += 1
            position /= 2
            width /= 2
            // While more than one node of this layer follows from what was asked for, none is missing.
            if width <= 1 { result += layers[level][position ^ 1] }
        }
        return result
    }
}

/// Runs `Tools/bep3/bep3.py`.
public struct Version1Reference: Decodable, Sendable {
    /// Hex.
    public var info: String
    public var v1: String

    public static func build(_ path: URL, pieceLength: Int, isPrivate: Bool = false, source: String? = nil) async throws -> Version1Reference {
        let data = try await Version2Reference.runPython("bep3", ["--piece-length", String(pieceLength)] + (isPrivate ? ["--private"] : [])
            + (source.map { ["--source", $0] } ?? []) + [path.path(percentEncoded: false)])
        return try JSONDecoder().decode(Version1Reference.self, from: data)
    }
}

/// Runs `Tools/bep52/bep52.py build`.
public struct Version2Reference: Decodable, Sendable {
    public struct File: Decodable, Sendable {
        public var path: [String]
        public var length: Int64
        public var root: String
    }
    public struct Failure: Error {}

    public var torrent: String
    public var info: String
    public var v1: String?
    public var v2: String
    public var files: [File]
    public var layers: [String: String]

    public static func build(_ path: URL, _ version: TorrentFixture.Version, pieceLength: Int, isPrivate: Bool = false) async throws -> Version2Reference {
        let data = try await run(["build", "--version", version == .v2 ? "2" : "hybrid", "--piece-length", String(pieceLength)]
            + (isPrivate ? ["--private"] : []) + [path.path(percentEncoded: false)])
        return try JSONDecoder().decode(Version2Reference.self, from: data)
    }

    /// Roots of the trees over files of these sizes that consist of the letter a.
    public static func roots(ofSizes sizes: [Int]) async throws -> [String] {
        try JSONDecoder().decode([String].self, from: try await run(["tree", "--leaves", sizes.map(String.init).joined(separator: ",")]))
    }

    private static func run(_ arguments: [String]) async throws -> Data { try await runPython("bep52", arguments) }

    /// The tool of this name in `Tools`.
    static func runPython(_ tool: String, _ arguments: [String]) async throws -> Data {
        let folder = try TemporaryDirectory()
        let output = folder.url.appending(path: "out")
        try Data().write(to: output)
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = [root.appending(path: "Tools/\(tool)/\(tool).py").path(percentEncoded: false)] + arguments
        process.standardOutput = try FileHandle(forWritingTo: output)
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { throw Failure() }
        return try Data(contentsOf: output)
    }
}

private extension String {
    var data: Data { Data(utf8) }
}
