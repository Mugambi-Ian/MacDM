import CryptoKit
import Foundation
import MacDMModels
import MacDMTestSupport
import MacDMTorrent
import Testing

/// A made-up home folder with the lists of other download managers and torrent apps in it.
struct OtherAppFixture {
    let directory: TemporaryDirectory
    var home: URL { directory.url.appending(path: "home", directoryHint: .isDirectory) }
    /// Where the other apps have put things.
    var media: URL { directory.url.appending(path: "media", directoryHint: .isDirectory) }
    var paths: AppPaths { directory.paths }

    init() throws {
        directory = try TemporaryDirectory()
        for folder in [home, media, paths.defaultDownloadDirectory] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    static func path(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    @discardableResult
    func write(_ data: Data, _ path: String) throws -> URL {
        let file = home.appending(path: path, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    static let transmission = "Library/Application Support/Transmission/"
    static let qBittorrent = "Library/Application Support/qBittorrent/"
    static let motrix = "Library/Application Support/Motrix/"

    func addTransmission(_ torrent: TorrentFixture, _ resume: [String: Bencode]?) throws {
        try write(torrent.metainfo, Self.transmission + "Torrents/\(torrent.infoHashHex).torrent")
        if let resume { try write(Bencode.object(resume).encoded(), Self.transmission + "Resume/\(torrent.infoHashHex).resume") }
    }

    /// As libtorrent writes it. `pieces`: which there are; nil: all.
    static func resume(_ torrent: TorrentFixture, at folder: URL, pieces: Set<Int>? = nil, _ more: [String: Bencode] = [:]) -> [String: Bencode] {
        ["file-format": .string("libtorrent resume file"), "info-hash": .bytes(torrent.infoHash), "save_path": .string(path(folder)),
         "name": .string(torrent.name), "added_time": .integer(1_700_000_000), "total_uploaded": .integer(4_096),
         "pieces": .bytes(Data((0..<torrent.pieceCount).map { pieces?.contains($0) == false ? 0 : 1 }))].merging(more) { $1 }
    }

    /// qBittorrent keeps only the `info` dictionary next to its resume file.
    func addQBittorrent(_ torrent: TorrentFixture, _ resume: [String: Bencode]) throws {
        try write(Data("d4:info".utf8) + torrent.info + Data("e".utf8), Self.qBittorrent + "BT_backup/\(torrent.infoHashHex).torrent")
        try write(Bencode.object(resume).encoded(), Self.qBittorrent + "BT_backup/\(torrent.infoHashHex).fastresume")
    }

    func addDeluge(_ torrents: [(TorrentFixture, [String: Bencode])]) throws {
        for (torrent, _) in torrents { try write(torrent.metainfo, ".config/deluge/state/\(torrent.infoHashHex).torrent") }
        let values = Dictionary(uniqueKeysWithValues: torrents.map { ($0.infoHashHex, Bencode.bytes(Bencode.object($1).encoded())) })
        try write(Bencode.object(values).encoded(), ".config/deluge/state/torrents.fastresume")
    }

    /// Writes the start of a file, as an app that has not finished it.
    func writePart(_ torrent: TorrentFixture, _ index: Int = 0, bytes: Int64, to path: String) throws {
        let file = media.appending(path: path, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try torrent.files[index].content.data(0..<bytes).write(to: file)
    }

    /// MacDM may put files of its own next to them.
    func expectUnchanged(_ before: [String: String], sourceLocation: SourceLocation = #_sourceLocation) throws {
        let now = try fingerprints()
        #expect(now.filter { before[$0.key] != nil } == before, sourceLocation: sourceLocation)
    }

    /// Everything about everything that is the other apps'.
    func fingerprints() throws -> [String: String] {
        var result: [String: String] = [:]
        for root in [home, media].map(Self.path) {
            for name in FileManager.default.enumerator(atPath: root)?.compactMap({ $0 as? String }) ?? [] where !name.contains(".macdmpart") {
                var info = stat()
                guard lstat(root + "/" + name, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
                let isFile = info.st_mode & S_IFMT == S_IFREG
                let hash = isFile ? SHA256.hash(data: try Data(contentsOf: URL(filePath: root + "/" + name))).description : ""
                // A folder changes when MacDM puts its own file next to those that are there.
                result[root + "/" + name] = isFile ? "\(hash) \(info.st_mtimespec) \(info.st_ctimespec) \(info.st_ino) \(info.st_mode)" : "\(info.st_ino)"
            }
        }
        return result
    }
}
