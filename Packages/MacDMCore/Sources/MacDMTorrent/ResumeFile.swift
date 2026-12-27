import Foundation
import MacDMModels
import MacDMStore
import Synchronization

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

        init(size: Int64, modified: Int64) {
            self.size = size
            self.modified = modified
        }

        init(_ information: stat) {
            let time = information.st_mtimespec
            self.init(size: Int64(information.st_size), modified: Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec))
        }
    }

    /// A move or rename of the whole torrent that has been announced and may or may not have happened.
    struct Move: Codable, Sendable, Equatable {
        /// Absolute paths of the file or folder.
        var from: String
        var to: String
        /// To another volume: everything has been copied and compared, and only the name of the copy and the
        /// deletion of the old files may be missing. The old files as they were copied, one for each file of
        /// the metainfo.
        var copied: [Stamp?]?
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
    /// Where the finished files were before the last move: the job may not have heard of it.
    var formerPlace: String?

    /// After a crash: was the move carried out? Until the copy has its name the old place counts, and what
    /// there is of a copy is deleted. After that the new one counts, and the old files are deleted once
    /// `save` has recorded that. `move` stays when that is not possible now, as when a disk is away.
    func settled(_ metainfo: Metainfo, _ fault: @escaping @Sendable (TorrentMover.Step) throws(StorageError) -> Void = { (_) throws(StorageError) in },
                 save: (TorrentResume) -> Bool = { _ in true }) -> TorrentResume {
        guard let move else { return self }
        var result = self
        result.move = nil
        guard path == move.from || path == move.to else { return result }
        let isAtSource = Self.exists(move.from), isAtTarget = Self.exists(move.to), isUnfinished = Self.exists(move.to + TorrentMover.temporarySuffix)
        var mover: TorrentMover?
        if metainfo.state().files.count == files.count {
            let names = zip(result.merged(metainfo.state().files), files).map { file, saved in
                var file = file
                file.wanted = saved.wanted
                return file
            }
            let source = FileLayout(path: move.from, metainfo: metainfo, files: names).asFound
            var target = source
            let place = FileLayout(path: move.to, metainfo: metainfo, files: names)
            (target.directory, target.root) = (place.directory, place.root)
            mover = TorrentMover(source: source, target: target, lengths: metainfo.files.map(\.length), fault: fault)
        }
        if let copied = move.copied, !isUnfinished, isAtTarget {
            result.path = move.to
            result.formerPlace = move.from
            result.move = move
            if path != move.to, !save(result) {
                result = self
            } else if mover?.settle(copied) != false {
                result.move = nil
            }
            return result
        }
        // It was recorded there, so it is there: its disk is away.
        if move.copied != nil, path == move.to { return self }
        if !isAtSource, isAtTarget {
            result.path = move.to
            result.formerPlace = move.from
        } else {
            result.path = move.from
        }
        if isAtSource { mover?.deleteTemporary() }
        return result
    }

    private static func exists(_ path: String) -> Bool {
        var information = stat()
        return lstat(path, &information) == 0
    }

    /// Where the finished files of a job are that says `final`. The record is written before the job is.
    func place(insteadOf final: String) -> String {
        guard isComplete, path != final, path.hasPrefix("/"), path != "/", Self.exists(path), final == formerPlace || !Self.exists(final) else { return final }
        return path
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

/// Which torrents are being moved, so that their records are not taken for those of a crash.
private final class MoveRegistry: Sendable {
    private struct State {
        var moving: Set<String> = []
        var settling: Set<String> = []
    }
    private let state = Mutex(State())

    func begin(_ hash: String) { state.withLock { _ = $0.moving.insert(hash) } }
    func end(_ hash: String) { state.withLock { _ = $0.moving.remove(hash) } }

    /// False when it is being moved. Waits for somebody who is settling the same.
    func beginSettling(_ hash: String) -> Bool {
        while true {
            let answer: Bool? = state.withLock {
                if $0.moving.contains(hash) { return false }
                return $0.settling.insert(hash).inserted ? true : nil
            }
            if let answer { return answer }
            usleep(5_000)
        }
    }
    func endSettling(_ hash: String) { state.withLock { _ = $0.settling.remove(hash) } }
}

/// Metainfo and resume files in the data directory.
struct TorrentFiles: Sendable {
    let directory: URL
    private let moves = MoveRegistry()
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

    func loadMetainfo(_ hash: InfoHash) -> Data? { Self.read(metainfoURL(hash), limit: BencodeDecoder.storedLimit) }

    func saveResume(_ resume: TorrentResume, for hash: InfoHash) throws {
        try prepare()
        try AtomicFile.write(try JSONEncoder().encode(resume), to: resumeURL(hash), permissions: 0o600)
    }

    /// nil when missing or damaged; the files are then checked instead.
    func loadResume(_ hash: InfoHash) -> TorrentResume? {
        guard let resume = Self.decode(resumeURL(hash)), resume.infoHash == hash.hex else { return nil }
        return resume
    }

    /// The record after a move that a crash has cut short was settled. One that is going on is left alone.
    func settledResume(_ hash: InfoHash, _ metainfo: Metainfo, _ fault: @escaping @Sendable (TorrentMover.Step) throws(StorageError) -> Void) -> TorrentResume? {
        guard moves.beginSettling(hash.hex) else {
            var resume = loadResume(hash)
            resume?.move = nil
            return resume
        }
        defer { moves.endSettling(hash.hex) }
        guard let resume = loadResume(hash) else { return nil }
        let settled = resume.settled(metainfo, fault) { (try? saveResume($0, for: hash)) != nil }
        if settled != resume { try? saveResume(settled, for: hash) }
        return settled
    }

    func moveBegins(_ hash: InfoHash) { moves.begin(hash.hex) }
    func moveEnds(_ hash: InfoHash) { moves.end(hash.hex) }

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
