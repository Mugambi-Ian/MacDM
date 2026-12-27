import Foundation
import MacDMModels
import MacDMStore

/// Contents of `<data>/torrents/<infohash>.resume`.
struct TorrentResume: Codable, Sendable, Equatable {
    static let currentVersion = 1
    static let maximumPeers = 200

    struct File: Codable, Sendable, Equatable {
        var wanted: Bool
        var priority: Int
        /// Below the folder of the torrent. nil in older records: as in the metainfo.
        var path: [String]?
        /// What it was called before a rename that is only certain once the file has been seen there.
        var formerPath: [String]?
        /// Of a finished file: its length and the time of its last change, to notice one that was replaced
        /// while MacDM was closed. nil in older records.
        var stamp: Stamp?
    }

    struct Stamp: Codable, Sendable, Equatable {
        var size: Int64
        /// Nanoseconds since 1970.
        var modified: Int64
    }

    /// A move or rename of the whole torrent that has been announced and may or may not have happened.
    struct Move: Codable, Sendable, Equatable {
        /// Absolute paths of the file or folder.
        var from: String
        var to: String
    }

    var version = currentVersion
    var infoHash: String
    var jobID: UUID
    /// Verified pieces, as on the wire.
    var pieces: Data
    /// Set while every piece has to be verified again, whatever `pieces` says.
    var needsCheck = false
    /// Absolute path of the partial or, once complete, final file or folder.
    var path: String
    var isComplete = false
    /// In the order of `TorrentState.files`.
    var files: [File]
    var uploaded: Int64 = 0
    var downloaded: Int64 = 0
    var seededSeconds: Double = 0
    /// `address:port`.
    var peers: [String] = []
    var move: Move?

    /// After a crash: was the move carried out? Where both places have the torrent, the old one counts;
    /// it is complete until the record says otherwise. A copy that was not finished is deleted.
    func settled(_ metainfo: Metainfo, _ fault: @escaping @Sendable (TorrentMover.Step) throws(StorageError) -> Void = { (_) throws(StorageError) in }) -> TorrentResume {
        guard let move else { return self }
        var result = self
        result.move = nil
        var information = stat()
        let isAtSource = lstat(move.from, &information) == 0
        if !isAtSource, lstat(move.to, &information) == 0 { result.path = move.to } else { result.path = move.from }
        if isAtSource, metainfo.state().files.count == files.count {
            let names = result.merged(metainfo.state().files)
            let layout = FileLayout(path: move.to, metainfo: metainfo, files: names)
            TorrentMover(source: layout, target: layout, lengths: metainfo.files.map(\.length)).deleteTemporary()
        }
        return result
    }

    /// The folder of the partial download when it is not `directory`: it was moved, and the app stopped
    /// before the job knew.
    func partialElsewhere(than directory: String) -> String? {
        guard !isComplete, path.hasPrefix("/"), path.hasSuffix(FileName.partSuffix), pieces.contains(where: { $0 != 0 }) else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        var information = stat()
        guard URL(filePath: folder).standardizedFileURL != URL(filePath: directory).standardizedFileURL, lstat(path, &information) == 0 else { return nil }
        // Both: the owner chose another folder, and it has begun there.
        guard lstat((directory as NSString).appendingPathComponent((path as NSString).lastPathComponent), &information) != 0 else { return nil }
        return folder
    }

    /// The files as the job has them, under the names that this record knows.
    func merged(_ selection: [TorrentFile]) -> [TorrentFile] {
        guard files.count == selection.count else { return selection }
        return zip(selection, files).map { file, saved in
            var file = file
            if let path = saved.path, TorrentContent.isSafe(path) { file.path = path }
            return file
        }
    }
}

/// Metainfo and resume files in the data directory.
struct TorrentFiles: Sendable {
    let directory: URL
    /// Records of the other downloads.
    private let others: URL

    init(paths: AppPaths) {
        others = paths.resumeDirectory
        directory = paths.dataDirectory.appending(path: "torrents", directoryHint: .isDirectory)
    }

    func metainfoURL(_ hash: InfoHash) -> URL { url(hash.hex + ".torrent") }
    func resumeURL(_ hash: InfoHash) -> URL { url(hash.hex + ".resume") }
    private func url(_ name: String) -> URL { directory.appending(path: name, directoryHint: .notDirectory) }

    private func prepare() throws {
        for folder in [directory.deletingLastPathComponent(), directory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    func saveMetainfo(_ data: Data, for hash: InfoHash) throws {
        try prepare()
        // Tracker addresses can contain passkeys.
        try AtomicFile.write(data, to: metainfoURL(hash), permissions: 0o600)
    }

    func loadMetainfo(_ hash: InfoHash) -> Data? { Self.read(metainfoURL(hash), limit: BencodeDecoder.metainfoLimit) }

    func saveResume(_ resume: TorrentResume, for hash: InfoHash) throws {
        try prepare()
        try AtomicFile.write(try JSONEncoder().encode(resume), to: resumeURL(hash), permissions: 0o600)
    }

    /// nil when missing or damaged; the files are then checked instead.
    func loadResume(_ hash: InfoHash) -> TorrentResume? {
        guard let resume = Self.decode(resumeURL(hash)), resume.infoHash == hash.hex else { return nil }
        return resume
    }

    func deleteResume(_ hash: InfoHash) { try? FileManager.default.removeItem(at: resumeURL(hash)) }

    /// Every readable resume file. For jobs that are known only by id, and to keep two torrents with
    /// the same name apart.
    func allResumes() -> [TorrentResume] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasSuffix(".resume") }.compactMap { Self.decode(url($0)) }
    }

    /// Whether a download that is no torrent has its partial file at `path`. It may be of the same name.
    func isPartialFileOfOther(_ path: String, than job: Job.ID) -> Bool {
        struct Record: Decodable { var jobID: UUID; var partPath: String }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: others.path(percentEncoded: false))) ?? []
        return names.contains { name in
            guard name.hasSuffix(".json"), let data = Self.read(others.appending(path: name, directoryHint: .notDirectory), limit: 16 * 1024 * 1024),
                  let record = try? JSONDecoder().decode(Record.self, from: data)
            else { return false }
            return record.jobID != job && record.partPath == path
        }
    }

    private static func decode(_ url: URL) -> TorrentResume? {
        guard let data = read(url, limit: 32 * 1024 * 1024),
              let resume = try? JSONDecoder().decode(TorrentResume.self, from: data),
              resume.version == TorrentResume.currentVersion
        else { return nil }
        return resume
    }

    /// For other small files next to `torrents`.
    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try AtomicFile.write(data, to: url, permissions: 0o600)
    }

    /// nil when it cannot be read or is larger than `limit`.
    static func read(_ url: URL, limit: Int) -> Data? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}
