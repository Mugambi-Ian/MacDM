import Foundation
import MacDMModels

/// `torrents/<infohash>.torrent` and `.resume`, which `TorrentClient` writes, and `torrents/incoming`,
/// where `.torrent` files wait to become a job.
public final class FileTorrentStore: TorrentFileStoring {
    private let paths: AppPaths

    public init(paths: AppPaths) { self.paths = paths }

    public func metainfo(_ infoHash: String) -> Data? {
        guard let file = file(infoHash, "torrent") else { return nil }
        return (try? StoreFiles.read(file, limit: 32 * 1024 * 1024)) ?? nil
    }

    public func save(metainfo: Data, _ infoHash: String) throws {
        guard let file = file(infoHash, "torrent") else { throw EngineError.invalidTorrent("info-hash") }
        try StoreFiles.prepare(paths.torrentsDirectory, in: paths)
        // Tracker addresses can contain passkeys.
        try AtomicFile.write(metainfo, to: file, permissions: 0o600)
    }

    public func delete(_ infoHash: String) {
        if let file = file(infoHash, "torrent") { Self.remove(file) }
        deleteResume(infoHash)
    }

    public func deleteResume(_ infoHash: String) {
        if let file = file(infoHash, "resume") { Self.remove(file) }
    }

    public func fetchDirectory() throws -> URL {
        try StoreFiles.prepare(paths.torrentsDirectory, in: paths)
        try StoreFiles.prepare(paths.incomingTorrentsDirectory, in: paths)
        return paths.incomingTorrentsDirectory
    }

    /// Deletes the files of torrents that are in no job. Call it at launch only, with the whole list:
    /// a torrent that is still being added has no job yet. `fetching`: jobs whose `.torrent` file is
    /// not here yet; while there are any, what waits in `incoming` stays.
    public func deleteOrphans(keeping known: Set<String>, fetching: Bool) {
        let kept = Set(known.map { $0.lowercased() })
        for name in names(in: paths.torrentsDirectory) {
            // `<hash>.torrent`, `<hash>.resume`, or a temporary left beside one. Nothing else is ours.
            let hash = String(name.prefix { $0 != "." })
            let rest = name.dropFirst(hash.count)
            guard Self.isHash(hash), rest.hasPrefix(".torrent") || rest.hasPrefix(".resume"), !kept.contains(hash) else { continue }
            Self.remove(paths.torrentsDirectory.appending(path: name, directoryHint: .notDirectory))
        }
        guard !fetching else { return }
        for name in names(in: paths.incomingTorrentsDirectory) {
            Self.remove(paths.incomingTorrentsDirectory.appending(path: name, directoryHint: .notDirectory))
        }
    }

    private func names(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
    }

    /// nil unless `infoHash` is one, so that a damaged job list cannot name another file.
    private func file(_ infoHash: String, _ suffix: String) -> URL? {
        let hash = infoHash.lowercased()
        guard Self.isHash(hash) else { return nil }
        return paths.torrentsDirectory.appending(path: "\(hash).\(suffix)", directoryHint: .notDirectory)
    }

    /// 40 hex digits, or 64 for version 2.
    private static func isHash(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64) && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// `unlink`, which cannot take a folder.
    private static func remove(_ file: URL) { _ = unlink(file.path(percentEncoded: false)) }
}
