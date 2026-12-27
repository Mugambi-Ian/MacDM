import Foundation
import MacDMModels
import MacDMTorrent

/// `Torrents/<hash>.torrent` or `.magnet` and `Resume/<hash>.resume` (spec/15 section 3.1).
struct TransmissionReader: AppReading {
    private let torrents: URL
    private let resume: URL

    init(home: URL) {
        let folder = home.appending(path: OtherApp.transmission.folder, directoryHint: .isDirectory)
        torrents = folder.appending(path: "Torrents", directoryHint: .isDirectory)
        resume = folder.appending(path: "Resume", directoryHint: .isDirectory)
    }

    private static func isEntry(_ name: String) -> Bool { name.hasSuffix(".torrent") || name.hasSuffix(".magnet") }

    func isPresent() -> Bool { AppFiles.names(in: torrents)?.contains(where: Self.isEntry) == true }

    func forEach(_ body: (AppEntry) throws -> Void) throws {
        guard let names = AppFiles.names(in: torrents) else { throw OtherAppProblem.unreadable }
        for name in names where Self.isEntry(name) {
            try Task.checkCancellation()
            let file = torrents.appending(path: name, directoryHint: .notDirectory)
            var entry: TorrentEntry
            if name.hasSuffix(".magnet") {
                guard let data = try? AppFiles.read(file, limit: 64 * 1024), let text = String(data: data, encoding: .utf8) else {
                    try body(.leftOut(.noTorrent))
                    continue
                }
                entry = TorrentEntry(source: .magnet(text))
            } else {
                entry = TorrentEntry(source: Self.oldMagnet(file).map { .magnet($0) } ?? .file(AppFiles.path(file)))
            }
            let stem = (name as NSString).deletingPathExtension
            if let data = try? AppFiles.read(resume.appending(path: stem + ".resume", directoryHint: .notDirectory), limit: AppFiles.resumeLimit),
               let values = try? BencodeDecoder.decode(data, limit: AppFiles.resumeLimit) {
                Self.add(values, to: &entry)
            }
            try body(.torrent(entry))
        }
    }

    /// Up to version 3 a magnet link was a `.torrent` file with a `magnet-info` dictionary in it.
    private static func oldMagnet(_ file: URL) -> String? {
        guard let data = try? AppFiles.read(file, limit: 256 * 1024), let values = try? BencodeDecoder.decode(data, limit: 256 * 1024),
              values["info"] == nil, let magnet = values["magnet-info"], let hash = magnet["info_hash"]?.bytesValue
        else { return nil }
        let tiers = (values["announce-list"]?.listValue ?? []).compactMap { $0.listValue?.compactMap(\.stringValue) }
        return MagnetText.make(v1: hash, v2: nil, name: magnet["display-name"]?.stringValue,
                               trackers: tiers.isEmpty ? [values["announce"]?.stringValue].compactMap { $0 } : tiers.flatMap { $0 })
    }

    private static func add(_ values: Bencode, to entry: inout TorrentEntry) {
        /// Version 4.1 writes `_` where earlier ones write `-`.
        func value(_ key: String) -> Bencode? { values[key] ?? values[key.replacingOccurrences(of: "-", with: "_")] }
        entry.directory = AppFiles.directory(value("destination")?.stringValue)
        entry.otherDirectories = [AppFiles.directory(value("incomplete-dir")?.stringValue)].compactMap { $0 }
        entry.paths = (value("files")?.listValue ?? []).map { $0.stringValue ?? "" }
        entry.unwanted = (value("dnd")?.listValue ?? []).map { $0.integerValue ?? 0 != 0 }
        entry.priorities = (value("priority")?.listValue ?? []).map { Int(min(max($0.integerValue ?? 0, -1), 1)) }
        entry.suffix = ".part"
        entry.added = AppFiles.date(value("added-date")?.integerValue)
        entry.completed = AppFiles.date(value("done-date")?.integerValue)
        entry.uploaded = max(value("uploaded")?.integerValue ?? 0, 0)
        if let blocks = (value("progress")?["blocks"] ?? value("progress")?["bitfield"])?.bytesValue {
            entry.progress = switch blocks {
            case Data("all".utf8): .everything
            case Data("none".utf8): .nothing
            default: .blocks(blocks)
            }
        }
    }
}

/// A magnet link from its parts.
enum MagnetText {
    static func make(v1: Data?, v2: Data?, name: String?, trackers: [String]) -> String? {
        func hex(_ data: Data?, _ count: Int) -> String? {
            guard let data, data.count == count, data.contains(where: { $0 != 0 }) else { return nil }
            return data.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        }
        let topics = [hex(v1, 20).map { "urn:btih:" + $0 }, hex(v2, 32).map { "urn:btmh:1220" + $0 }].compactMap { $0 }
        guard !topics.isEmpty else { return nil }
        func escaped(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.intersection(CharacterSet(charactersIn: "\u{20}"..."\u{7E}"))) ?? ""
        }
        var parts = topics.map { "xt=" + $0 }
        if let name, !name.isEmpty { parts.append("dn=" + escaped(String(name.prefix(1_000)))) }
        parts += trackers.prefix(100).filter { $0.utf8.count <= 2_048 }.map { "tr=" + escaped($0) }
        var text = "magnet:?" + parts.joined(separator: "&")
        // The reader of magnet links takes no longer ones.
        while text.utf8.count > 60 * 1024, parts.count > 1 {
            parts.removeLast()
            text = "magnet:?" + parts.joined(separator: "&")
        }
        return text
    }
}
