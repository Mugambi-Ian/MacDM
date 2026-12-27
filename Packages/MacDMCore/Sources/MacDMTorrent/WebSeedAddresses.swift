import Foundation
import MacDMModels

/// Where a web seed has the files of a torrent (BEP 19). Built from the names exactly as the torrent
/// has them, because the server knows nothing of what MacDM makes of them on disk.
struct WebSeedAddresses: Sendable {
    /// Percent-encoded, one for each entry of `Metainfo.files`. nil for padding.
    private let paths: [String?]
    private let isSingleFile: Bool

    /// Parses the metadata again: not on a session's queue.
    init?(_ metainfo: Metainfo) {
        guard let info = try? BencodeDecoder.decode(metainfo.rawInfo, limit: BencodeDecoder.metainfoLimit),
              let name = (info["name.utf-8"] ?? info["name"])?.bytesValue
        else { return nil }
        isSingleFile = metainfo.isSingleFile
        guard !metainfo.isSingleFile else {
            paths = metainfo.files.map { $0.isPadding ? nil : Self.encode([name]) }
            return
        }
        var found: [String?]
        if let list = info["files"]?.listValue {
            found = list.map { entry in (entry["path.utf-8"] ?? entry["path"])?.listValue.map { Self.encode([name] + $0.compactMap(\.bytesValue)) } }
        } else {
            guard let top = info["file tree"]?.dictionaryValue else { return nil }
            var rest: [String] = []
            Self.collect(top, [name], &rest)
            var next = rest.makeIterator()
            // Gaps between files are not in the tree; links are, and are empty.
            found = metainfo.files.map { $0.isPadding && $0.length > 0 ? nil : next.next() }
        }
        guard found.count == metainfo.files.count else { return nil }
        for (index, file) in metainfo.files.enumerated() where file.isPadding { found[index] = nil }
        paths = found
    }

    /// In the order of `FileTree`.
    private static func collect(_ folder: [Data: Bencode], _ parent: [Data], _ result: inout [String]) {
        for (key, value) in folder.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            guard let content = value.dictionaryValue else { continue }
            if content[Data()] != nil { result.append(encode(parent + [key])) } else { collect(content, parent + [key], &result) }
        }
    }

    private static func encode(_ parts: [Data]) -> String {
        parts.map { part in
            part.map { byte in
                switch byte {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                     UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                    String(UnicodeScalar(byte))
                default: String(format: "%%%02X", byte)
                }
            }.joined()
        }.joined(separator: "/")
    }

    /// `base` is the address of the file itself, or of the folder that holds the torrent.
    func url(_ base: String, file: Int) -> URL? {
        guard paths.indices.contains(file), let path = paths[file] else { return nil }
        let base = base.prefix { $0 != "#" }
        if isSingleFile { return URL(string: base.hasSuffix("/") ? base + path : String(base)) }
        return URL(string: base + (base.hasSuffix("/") ? "" : "/") + path)
    }
}
