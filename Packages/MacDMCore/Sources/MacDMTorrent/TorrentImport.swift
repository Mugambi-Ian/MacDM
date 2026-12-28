import Foundation
import MacDMModels

/// A `.torrent` file of another app, for the import module: what is in it, and what its files are
/// called there.
package struct TorrentDescription: Sendable {
    package struct File: Sendable {
        /// Position among all files of the torrent, padding included: other apps count those too.
        package var index: Int
        /// In the torrent's byte stream.
        package var offset: Int64
        package var length: Int64
        /// As the torrent has it, below the folder of the torrent. Never leaves that folder.
        package var rawPath: [String]
    }

    /// Sanitised.
    package let name: String
    /// As the torrent has it. One path component.
    package let rawName: String
    package let isSingleFile: Bool
    package let state: TorrentState
    /// In the order of `TorrentState.files`.
    package let files: [File]
    package let fileCount: Int
    package let totalLength: Int64
    private let metainfo: Metainfo

    package init(_ data: Data) throws(EngineError) {
        // qBittorrent keeps the piece layers of a version 2 torrent elsewhere. Peers have them.
        let metainfo = try Metainfo(torrentFile: data, isStored: true)
        self.metainfo = metainfo
        name = metainfo.name
        isSingleFile = metainfo.isSingleFile
        state = metainfo.state()
        fileCount = metainfo.files.count
        totalLength = metainfo.totalLength
        let info = try? BencodeDecoder.decode(metainfo.rawInfo, limit: BencodeDecoder.storedLimit)
        rawName = Self.component(info?["name.utf-8"] ?? info?["name"]) ?? metainfo.name
        let list = info?["files"]?.listValue ?? []
        files = metainfo.visibleFiles.map { index in
            let file = metainfo.files[index]
            var path = file.path
            if list.indices.contains(index), let parts = (list[index]["path.utf-8"] ?? list[index]["path"])?.listValue {
                let raw = parts.compactMap(Self.component)
                if raw.count == path.count { path = raw }
            }
            return File(index: index, offset: file.offset, length: file.length, rawPath: metainfo.isSingleFile ? [] : path)
        }
    }

    private static func component(_ value: Bencode?) -> String? {
        guard let bytes = value?.bytesValue else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        return TorrentContent.isSafe([text]) ? text : nil
    }

    /// Whether `pieces`, one byte or bit for each `length` bytes of the torrent, covers a file.
    package func covers(_ file: File, unit length: Int64, _ has: (Int) -> Bool) -> Bool {
        guard file.length > 0, length > 0 else { return true }
        return (Int(file.offset / length)...Int((file.offset + file.length - 1) / length)).allSatisfy(has)
    }

    fileprivate var hash: InfoHash { metainfo.infoHash }
    fileprivate var pieceCount: Int { metainfo.pieceCount }
}

/// A magnet link of another app.
package struct MagnetDescription: Sendable {
    package let name: String
    package let url: URL
    package let state: TorrentState

    package init(_ text: String) throws(EngineError) {
        let link = try MagnetLink(text)
        let uri = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: uri) else { throw .invalidTorrent("magnet link") }
        name = link.displayName ?? link.infoHash.hex
        self.url = url
        state = link.state(uri: uri)
    }
}

/// Puts torrents where the torrent client finds them. The jobs are added by the caller.
package struct TorrentImportStore: Sendable {
    private let files: TorrentFiles

    package init(paths: AppPaths) { files = TorrentFiles(paths: paths) }

    /// Returns where the `.torrent` file was saved.
    package func save(_ torrent: TorrentDescription, data: Data) throws -> URL {
        try files.saveMetainfo(data, for: torrent.hash)
        return files.metainfoURL(torrent.hash)
    }

    /// Says that the partial download of `job` is at `path`. Every piece of it is checked at the first start.
    package func savePartial(_ torrent: TorrentDescription, job: Job.ID, path: String, files selection: [TorrentFile]) throws {
        try files.saveResume(TorrentResume(
            infoHash: torrent.hash.hex, jobID: job, pieces: Bitfield(count: torrent.pieceCount).data, needsCheck: true, path: path,
            files: selection.map { TorrentResume.File(wanted: $0.wanted, priority: $0.priority, path: $0.path) }), for: torrent.hash)
    }

    /// Takes back what the two others saved.
    package func delete(_ torrent: TorrentDescription) { delete(torrent.hash) }

    /// What a torrent is saved under, to take it back in a later run.
    package func key(_ torrent: TorrentDescription) -> String { torrent.hash.hex }

    package func delete(key: String) {
        if let wire = Digest20(hex: key) { delete(InfoHash(v1: wire)) }
    }

    private func delete(_ hash: InfoHash) {
        files.deleteResume(hash)
        try? FileManager.default.removeItem(at: files.metainfoURL(hash))
    }

    package static func cleanTrackers(_ tiers: [[String]]) -> [[String]] { Metainfo.cleanTiers(tiers) }
    package static func cleanWebSeeds(_ addresses: [String]) -> [String] { Metainfo.cleanWebSeeds(addresses) }
}
