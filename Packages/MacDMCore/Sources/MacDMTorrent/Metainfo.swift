import Foundation
import MacDMModels

/// A parsed `.torrent` file. Everything in it has been checked (spec/13 sections 4 and 5).
struct Metainfo: Sendable, Equatable {
    struct File: Sendable, Equatable {
        /// Sanitised, relative to the torrent's folder. Empty for padding.
        var path: [String]
        var length: Int64
        /// Position in the torrent's byte stream.
        var offset: Int64
        /// Padding (BEP 47) and symbolic links: never written to disk, read as zeros.
        var isPadding: Bool
    }

    static let maximumTotal: Int64 = 1 << 40
    static let maximumFiles = 100_000
    static let maximumPathBytes = 1_024
    static let pieceLengths: ClosedRange<Int64> = (16 * 1024)...(64 * 1024 * 1024)
    private static let maximumAddresses = 100
    private static let maximumAddressLength = 2_048

    let infoHash: InfoHash
    /// The `info` value exactly as received.
    let rawInfo: Data
    let name: String
    let isSingleFile: Bool
    let pieceLength: Int64
    /// Version 1. Empty for a pure version 2 torrent.
    let pieceHashes: [Digest20]
    /// nil: a version 1 torrent.
    private(set) var v2: Version2?
    let pieceCount: Int
    let files: [File]
    let totalLength: Int64
    let isPrivate: Bool
    let trackers: [[String]]
    let webSeeds: [String]
    private(set) var origin = Origin()

    /// What the maker of the torrent says about it. Not covered by the info-hash.
    struct Origin: Sendable, Equatable {
        var comment: String?
        var creator: String?
        var creationDate: Date?
    }

    /// Parses a `.torrent` file. Throws `.invalidTorrent`, `.unsafePath`, or `.hybridMismatch`.
    /// `isStored`: our own copy, in which piece layers can still be missing after a magnet link.
    init(torrentFile data: Data, isStored: Bool = false) throws(EngineError) {
        let top: (values: [Data: Bencode], ranges: [Data: Range<Int>])
        do {
            top = try BencodeDecoder.decodeDictionary(data, limit: BencodeDecoder.metainfoLimit)
        } catch {
            throw .invalidTorrent("bencode: \(error)")
        }
        let key = Data("info".utf8)
        guard let info = top.values[key], let range = top.ranges[key] else { throw .invalidTorrent("no info dictionary") }
        let start = data.startIndex
        let raw = Data(data[(start + range.lowerBound)..<(start + range.upperBound)])
        let values = Bencode.dictionary(top.values)
        try self.init(info: info, raw: raw, layers: values["piece layers"], needsLayers: !isStored, trackers: Self.trackers(values),
                      webSeeds: Self.webSeeds(values["url-list"]))
        origin = Origin(comment: Self.text(values["comment.utf-8"] ?? values["comment"], limit: 4_096),
                        creator: Self.text(values["created by"], limit: 256),
                        // From 1970 to the year 5138; anything else is a mistake.
                        creationDate: values["creation date"]?.integerValue.flatMap {
                            (1..<100_000_000_000).contains($0) ? Date(timeIntervalSince1970: TimeInterval($0)) : nil
                        })
    }

    /// Text for display: without control characters except line breaks, and cut to `limit` characters.
    private static func text(_ value: Bencode?, limit: Int) -> String? {
        guard let bytes = value?.bytesValue else { return nil }
        let text = String(decoding: bytes.prefix(limit * 4), as: UTF8.self).unicodeScalars
            .filter { $0 == "\n" || $0.properties.generalCategory != .control }.prefix(limit)
        let clean = String(String.UnicodeScalarView(text)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    /// For metadata fetched from peers (BEP 9). The caller compares `infoHash` with the one it wanted.
    init(rawInfo: Data, trackers: [[String]], webSeeds: [String]) throws(EngineError) {
        let info: Bencode
        do {
            info = try BencodeDecoder.decode(rawInfo, limit: BencodeDecoder.metainfoLimit)
        } catch {
            throw .invalidTorrent("bencode: \(error)")
        }
        try self.init(info: info, raw: rawInfo, layers: nil, needsLayers: false, trackers: Self.cleanTiers(trackers), webSeeds: webSeeds)
        // It is stored with its piece layers, and must be readable then.
        let layers = filesWithoutLayer.reduce(0) { $0 + ($1.pieceCount + 2) * 32 }
        guard rawInfo.count + layers <= BencodeDecoder.metainfoLimit * 9 / 10 || layers == 0 else { throw .invalidTorrent("too many pieces") }
    }

    private init(info: Bencode, raw: Data, layers: Bencode?, needsLayers: Bool, trackers: [[String]], webSeeds: [String]) throws(EngineError) {
        guard info.dictionaryValue != nil else { throw .invalidTorrent("info is not a dictionary") }
        let version = info["meta version"]?.integerValue ?? 1
        guard version <= 2 else { throw .invalidTorrent("made for a later version of BitTorrent") }
        guard let pieceLength = info["piece length"]?.integerValue, Self.pieceLengths.contains(pieceLength),
              pieceLength.nonzeroBitCount == 1
        else { throw .invalidTorrent("piece length") }
        guard let rawName = (info["name.utf-8"] ?? info["name"])?.bytesValue else { throw .invalidTorrent("no name") }
        name = try Self.component(rawName)
        self.pieceLength = pieceLength
        self.trackers = trackers
        self.webSeeds = webSeeds
        // 1 by the standard; common clients take any other number but 0 the same way.
        isPrivate = info["private"]?.integerValue ?? 0 != 0
        rawInfo = raw

        let tree = version == 2 ? try FileTree(info, name: name, pieceLength: pieceLength) : nil
        if let tree, info["pieces"] == nil, info["files"] == nil, info["length"] == nil {
            let (files, roots) = tree.aligned(pieceLength: pieceLength)
            try Self.checkCollisions(files)
            let map = Version2Map(files, roots: roots, pieceLength: pieceLength)
            self.files = files
            isSingleFile = tree.isSingleFile
            totalLength = files.last.map { $0.offset + $0.length } ?? 0
            pieceCount = map.files.reduce(0) { $0 + $1.pieceCount }
            pieceHashes = []
            infoHash = InfoHash(sha1: false, sha256: true, of: raw)
            v2 = Version2(roots: roots, layers: try FileTree.layers(layers, map, isComplete: needsLayers))
            return
        }

        guard let pieces = info["pieces"]?.bytesValue else { throw .invalidTorrent("no piece hashes") }
        var files: [File] = []
        switch (info["length"], info["files"]) {
        case (let length?, nil):
            guard let length = length.integerValue, length > 0, length <= Self.maximumTotal else { throw .invalidTorrent("length") }
            files = [File(path: [name], length: length, offset: 0, isPadding: false)]
            totalLength = length
            isSingleFile = true
        case (nil, let list?):
            guard let list = list.listValue, !list.isEmpty else { throw .invalidTorrent("files") }
            guard list.count <= Self.maximumFiles else { throw .unsafePath }
            var offset: Int64 = 0
            files.reserveCapacity(list.count)
            for entry in list {
                guard let length = entry["length"]?.integerValue, length >= 0, length <= Self.maximumTotal - offset
                else { throw .invalidTorrent("file length") }
                let attributes = entry["attr"]?.bytesValue ?? Data()
                let isPadding = attributes.contains(UInt8(ascii: "p")) || attributes.contains(UInt8(ascii: "l"))
                files.append(File(path: isPadding ? [] : try Self.path(entry, root: name), length: length,
                                  offset: offset, isPadding: isPadding))
                offset += length
            }
            guard offset > 0, files.contains(where: { !$0.isPadding }) else { throw .invalidTorrent("no content") }
            try Self.checkCollisions(files)
            totalLength = offset
            isSingleFile = false
        default:
            throw .invalidTorrent("needs either length or files")
        }

        let (whole, rest) = totalLength.quotientAndRemainder(dividingBy: pieceLength)
        guard pieces.count % 20 == 0, Int64(pieces.count / 20) == whole + (rest > 0 ? 1 : 0)
        else { throw .invalidTorrent("piece hashes do not match the size") }
        pieceHashes = stride(from: pieces.startIndex, to: pieces.endIndex, by: 20).compactMap { Digest20(pieces[$0..<($0 + 20)]) }

        pieceCount = pieceHashes.count
        self.files = files
        infoHash = InfoHash(sha1: true, sha256: tree != nil, of: raw)
        if let tree {
            let roots = try tree.roots(for: files, isSingleFile: isSingleFile, pieceLength: pieceLength)
            let map = Version2Map(files, roots: roots, pieceLength: pieceLength)
            // Pieces that are nothing but padding belong to no file.
            guard map.files.reduce(0, { $0 + $1.pieceCount }) == pieceCount else { throw .hybridMismatch }
            v2 = Version2(roots: roots, layers: try FileTree.layers(layers, map, isComplete: needsLayers))
        }
    }

    /// The caller has checked the hashes against the root.
    mutating func addLayer(_ hashes: [Hash32], root: Hash32) { v2?.layers[root] = hashes }

    /// A `.torrent` file with the same `info` bytes.
    func torrentFile() -> Data {
        var output = Data("d".utf8)
        func append(_ key: String, _ value: Data) {
            output.append(Bencode.string(key).encoded())
            output.append(value)
        }
        // Keys in sorted order.
        if let first = trackers.first?.first {
            append("announce", Bencode.string(first).encoded())
            append("announce-list", Bencode.list(trackers.map { .list($0.map(Bencode.string)) }).encoded())
        }
        append("info", rawInfo)
        if let v2 { append("piece layers", Bencode.dictionary(Dictionary(uniqueKeysWithValues: v2.layers.map { ($0.key.data, .bytes(Hash32.joined($0.value))) })).encoded()) }
        if !webSeeds.isEmpty { append("url-list", Bencode.list(webSeeds.map(Bencode.string)).encoded()) }
        output.append(UInt8(ascii: "e"))
        return output
    }

    /// Indexes into `files` of what the owner sees, in the order of `TorrentState.files`.
    var visibleFiles: [Int] { files.indices.filter { !files[$0].isPadding } }

    func state(magnet: String? = nil) -> TorrentState {
        TorrentState(infoHash: infoHash.hex, magnet: magnet, metadataComplete: true, pieceLength: pieceLength,
                     pieceCount: pieceCount, isPrivate: isPrivate,
                     files: visibleFiles.map { TorrentFile(path: files[$0].path, length: files[$0].length) },
                     trackers: trackers, webSeeds: webSeeds, infoHashV2: infoHash.v2Hex, metaVersion: metaVersion,
                     comment: origin.comment, creator: origin.creator, creationDate: origin.creationDate, infoHashV1: infoHash.v1?.hex)
    }

    // MARK: Paths

    static func component(_ bytes: Data) throws(EngineError) -> String {
        // Text that is not UTF-8 gets replacement characters; two files that then look alike are refused.
        let text = String(decoding: bytes, as: UTF8.self)
        guard !text.isEmpty, text != ".", text != "..", !text.hasPrefix("/"), bytes.count <= maximumPathBytes else { throw .unsafePath }
        if isPlain(bytes) { return text }
        let name = FileName.sanitise(text)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else { throw .unsafePath }
        return name
    }

    /// Most names: printable ASCII that sanitising leaves as it is. A torrent can have 100,000 of them.
    static func isPlain(_ name: Data) -> Bool {
        func isLetterOrDigit(_ byte: UInt8?) -> Bool {
            guard let byte else { return false }
            return (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        }
        return name.count <= 200 && isLetterOrDigit(name.first) && isLetterOrDigit(name.last)
            && name.allSatisfy { (0x20...0x7E).contains($0) && $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: ":") }
    }

    private static func path(_ entry: Bencode, root: String) throws(EngineError) -> [String] {
        guard let parts = (entry["path.utf-8"] ?? entry["path"])?.listValue else { throw .invalidTorrent("file path") }
        guard !parts.isEmpty, parts.count <= maximumPathBytes / 2 else { throw .unsafePath }
        var result: [String] = []
        for part in parts {
            guard let bytes = part.bytesValue else { throw .invalidTorrent("file path") }
            result.append(try component(bytes))
        }
        guard result.reduce(root.utf8.count, { $0 + 1 + $1.utf8.count }) <= maximumPathBytes else { throw .unsafePath }
        return result
    }

    /// Two files at one path, or a file where another needs a folder. Compares as loosely as any
    /// macOS volume format does.
    private static func checkCollisions(_ files: [File]) throws(EngineError) {
        /// Folders are known by number: with whole paths, deep ones would take memory for each of their folders.
        struct Key: Hashable {
            var parent: Int
            var name: String
        }
        var fileKeys: Set<Key> = []
        var folders: [Key: Int] = [:]
        for file in files where !file.isPadding {
            var key = Key(parent: 0, name: "")
            for (depth, part) in file.path.enumerated() {
                if depth > 0 {
                    let number = folders[key] ?? folders.count + 1
                    folders[key] = number
                    key.parent = number
                }
                // Most names, and much faster.
                key.name = part.utf8.allSatisfy { $0 < 0x80 } ? part.lowercased() : part.uppercased().lowercased().precomposedStringWithCanonicalMapping
            }
            guard fileKeys.insert(key).inserted else { throw .unsafePath }
        }
        guard !fileKeys.contains(where: { folders[$0] != nil }) else { throw .unsafePath }
    }

    // MARK: Addresses

    /// `http`, `https`, and `udp` only.
    static func isTracker(_ address: String) -> Bool { isAddress(address, schemes: ["http", "https", "udp"]) }

    private static func isAddress(_ address: String, schemes: Set<String>) -> Bool {
        guard address.utf8.count <= maximumAddressLength, let parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty
        else { return false }
        return schemes.contains(scheme)
    }

    private static func trackers(_ top: Bencode) -> [[String]] {
        let tiers = (top["announce-list"]?.listValue ?? []).map { ($0.listValue ?? []).compactMap(\.stringValue) }
        let clean = cleanTiers(tiers)
        return clean.isEmpty ? cleanTiers([[top["announce"]?.stringValue].compactMap { $0 }]) : clean
    }

    /// Drops what cannot be used and what is repeated.
    static func cleanTiers(_ tiers: [[String]]) -> [[String]] {
        var seen: Set<String> = []
        return tiers.map { tier in
            tier.filter { seen.count < maximumAddresses && isTracker($0) && seen.insert($0).inserted }
        }.filter { !$0.isEmpty }
    }

    private static func webSeeds(_ value: Bencode?) -> [String] {
        cleanWebSeeds(value?.stringValue.map { [$0] } ?? (value?.listValue ?? []).compactMap(\.stringValue))
    }

    static func cleanWebSeeds(_ addresses: [String]) -> [String] {
        var seen: Set<String> = []
        return addresses.filter {
            seen.count < maximumAddresses && isAddress($0, schemes: ["http", "https"]) && seen.insert($0).inserted
        }
    }
}
