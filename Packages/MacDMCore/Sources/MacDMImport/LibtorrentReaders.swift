import Foundation
import MacDMModels
import MacDMTorrent

/// What libtorrent writes about a torrent (spec/15 section 3.2). qBittorrent and Deluge both use it.
struct LibtorrentResume {
    let values: Bencode

    init(_ data: Data) throws {
        values = try BencodeDecoder.decode(data, limit: AppFiles.resumeLimit)
        guard values.dictionaryValue != nil else { throw OtherAppProblem.damaged }
    }

    var savePath: String? { AppFiles.directory(values["save_path"]?.stringValue) }

    /// When the app has no list of files yet.
    var magnet: String? {
        MagnetText.make(v1: values["info-hash"]?.bytesValue, v2: values["info-hash2"]?.bytesValue, name: values["name"]?.stringValue,
                        trackers: trackers.flatMap { $0 })
    }

    private var trackers: [[String]] { (values["trackers"]?.listValue ?? []).map { ($0.listValue ?? []).compactMap(\.stringValue) } }

    func entry(_ source: TorrentEntry.Source) -> TorrentEntry {
        var entry = TorrentEntry(source: source, directory: savePath)
        entry.paths = (values["mapped_files"]?.listValue ?? []).map { $0.stringValue ?? "" }
        let priorities = (values["file_priority"]?.listValue ?? []).map { $0.integerValue ?? 4 }
        entry.unwanted = priorities.map { $0 == 0 }
        // 1 to 7, 4 is normal.
        entry.priorities = priorities.map { $0 == 0 || $0 == 4 ? 0 : $0 < 4 ? -1 : 1 }
        entry.trackers = TorrentImportStore.cleanTrackers(trackers)
        entry.webSeeds = TorrentImportStore.cleanWebSeeds((values["url-list"]?.listValue ?? []).compactMap(\.stringValue))
        entry.uploaded = max(values["total_uploaded"]?.integerValue ?? 0, 0)
        entry.added = AppFiles.date(values["added_time"]?.integerValue)
        entry.completed = AppFiles.date(values["completed_time"]?.integerValue)
        if values["seed_mode"]?.integerValue == 1 {
            entry.progress = .everything
        } else if let pieces = values["pieces"]?.bytesValue {
            entry.progress = pieces.contains { $0 & 1 != 0 } ? .pieces(pieces) : .nothing
        }
        return entry
    }
}

/// `BT_backup/<id>.fastresume` and `<id>.torrent` (spec/15 section 3.3).
struct QBittorrentReader: AppReading {
    private let folder: URL
    private var backup: URL { folder.appending(path: "BT_backup", directoryHint: .isDirectory) }
    private static let suffix = ".fastresume"

    init(home: URL) { folder = home.appending(path: OtherApp.qBittorrent.folder, directoryHint: .isDirectory) }

    private var ids: [String]? { AppFiles.names(in: backup)?.filter { $0.hasSuffix(Self.suffix) }.map { String($0.dropLast(Self.suffix.count)) } }
    private var hasDatabase: Bool {
        (try? ReadOnlyFile(path: AppFiles.path(folder.appending(path: "torrents.db", directoryHint: .notDirectory))).identity().size) ?? 0 > 0
    }

    func isPresent() -> Bool { ids?.isEmpty == false || hasDatabase }

    func forEach(_ body: (AppEntry) throws -> Void) throws {
        // It is removed when qBittorrent goes back to files; the files stay, and grow old, when it goes over to it.
        if hasDatabase { throw OtherAppProblem.database }
        guard let ids else { throw OtherAppProblem.unreadable }
        for id in ids {
            try Task.checkCancellation()
            guard let data = try? AppFiles.read(backup.appending(path: id + Self.suffix, directoryHint: .notDirectory), limit: AppFiles.resumeLimit),
                  let resume = try? LibtorrentResume(data)
            else {
                try body(.leftOut(.unusable))
                continue
            }
            let file = AppFiles.path(backup.appending(path: id + ".torrent", directoryHint: .notDirectory))
            var entry: TorrentEntry
            if FileManager.default.fileExists(atPath: file) {
                entry = resume.entry(.file(file))
            } else if let magnet = resume.magnet {
                entry = resume.entry(.magnet(magnet))
            } else {
                try body(.leftOut(.noTorrent))
                continue
            }
            // `save_path` is where the files are now, which can be the folder for unfinished ones.
            if let final = AppFiles.directory(resume.values["qBt-savePath"]?.stringValue) {
                entry.otherDirectories = [entry.directory].compactMap { $0 }
                entry.directory = final
            }
            if let place = AppFiles.directory(resume.values["qBt-downloadPath"]?.stringValue) { entry.otherDirectories.append(place) }
            entry.suffix = ".!qB"
            try body(.torrent(entry))
        }
    }
}

/// `state/torrents.fastresume` and `state/<id>.torrent` (spec/15 section 3.4). `torrents.state` is a
/// Python pickle, which is a program rather than data, and is never read.
struct DelugeReader: AppReading {
    private let state: URL
    private static let limit = 256 * 1024 * 1024

    init(home: URL) {
        state = home.appending(path: OtherApp.deluge.folder, directoryHint: .isDirectory).appending(path: "state", directoryHint: .isDirectory)
    }

    func isPresent() -> Bool { AppFiles.names(in: state)?.contains { $0.hasSuffix(".torrent") || $0.hasPrefix("torrents.fastresume") } == true }

    private func load() throws -> [Data: Bencode] {
        var problem = OtherAppProblem.unreadable
        for name in ["torrents.fastresume", "torrents.fastresume.bak"] {
            guard let data = try? AppFiles.read(state.appending(path: name, directoryHint: .notDirectory), limit: Self.limit) else { continue }
            if let values = (try? BencodeDecoder.decode(data, limit: Self.limit))?.dictionaryValue { return values }
            problem = .damaged
        }
        throw problem
    }

    func forEach(_ body: (AppEntry) throws -> Void) throws {
        for (key, value) in try load().sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            try Task.checkCancellation()
            // It becomes part of a path.
            guard let id = String(data: key, encoding: .utf8), !id.isEmpty, id.utf8.count <= 64, id.allSatisfy(\.isHexDigit),
                  let data = value.bytesValue, let resume = try? LibtorrentResume(data)
            else {
                try body(.leftOut(.unusable))
                continue
            }
            let file = AppFiles.path(state.appending(path: id + ".torrent", directoryHint: .notDirectory))
            if FileManager.default.fileExists(atPath: file) {
                try body(.torrent(resume.entry(.file(file))))
            } else if let magnet = resume.magnet {
                try body(.torrent(resume.entry(.magnet(magnet))))
            } else {
                try body(.leftOut(.noTorrent))
            }
        }
    }
}
