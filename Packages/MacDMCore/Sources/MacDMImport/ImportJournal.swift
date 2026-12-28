import Foundation
import MacDMModels

/// What an import from other apps has made, written down as it is made (spec/15 section 4). An import
/// that ends takes its journal away. One that a crash or a power cut ended leaves it, and the next
/// launch takes back what it names and what the list does not have.
struct ImportJournal: Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable {
        /// The download it was made for.
        var job: UUID
        /// A torrent that was saved for MacDM's client.
        var hash: String?
        /// A copy of what another app had of a torrent, and which file or folder on the disk it is, so that
        /// nothing else that comes to be at that place is ever taken for it.
        var copy: String?
        var device: Int64?
        var inode: UInt64?
        /// A folder that was made for the copy.
        var folder: String?
    }

    /// Far more than the most that one import adds.
    static let limit = 64 << 20
    let file: URL

    static func directory(_ paths: AppPaths) -> URL { paths.dataDirectory.appending(path: "import-journal", directoryHint: .isDirectory) }

    init(paths: AppPaths) { file = Self.directory(paths).appending(path: UUID().uuidString + ".jsonl", directoryHint: .notDirectory) }
    private init(file: URL) { self.file = file }

    private var path: String { file.path(percentEncoded: false) }

    /// On the disk before it returns.
    func add(_ entry: Entry) throws {
        var line = try JSONEncoder().encode(entry)
        line.append(0x0A)
        let flags = O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC
        var descriptor = open(path, flags, 0o600)
        if descriptor < 0, errno == ENOENT {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            descriptor = open(path, flags, 0o600)
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == line.count, fsync(descriptor) == 0 else { throw POSIXError(.EIO) }
    }

    /// A copy that was just made at `path`.
    func add(copy path: String, folder: String?, for job: UUID) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(.ENOENT) }
        try add(Entry(job: job, copy: path, device: Int64(info.st_dev), inode: UInt64(info.st_ino), folder: folder))
    }

    func remove() {
        unlink(path)
        // Only while it is empty.
        rmdir(file.deletingLastPathComponent().path(percentEncoded: false))
    }

    /// Those of imports that did not end.
    static func leftBehind(_ paths: AppPaths) -> [ImportJournal] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory(paths).path(percentEncoded: false))) ?? []
        return names.filter { $0.hasSuffix(".jsonl") }.sorted().map { ImportJournal(file: directory(paths).appending(path: $0, directoryHint: .notDirectory)) }
    }

    /// A line that a crash cut off, or that is not one of these, says nothing.
    func entries() -> [Entry] {
        guard let data = try? ReadOnlyFile(path: path).readAll(limit: Self.limit) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(Entry.self, from: $0) }
    }

    /// Deletes the copy that an entry names, when that is still what is there.
    static func takeBack(_ entry: Entry) {
        // Only ever a partial download of MacDM's own.
        guard let copy = entry.copy, copy.hasPrefix("/"), (copy as NSString).lastPathComponent.contains(FileName.partSuffix) else { return }
        var info = stat()
        if lstat(copy, &info) == 0 {
            guard Int64(info.st_dev) == entry.device, UInt64(info.st_ino) == entry.inode else { return }
            guard (try? FileManager.default.removeItem(atPath: copy)) != nil else { return }
        } else if errno != ENOENT {
            return
        }
        if let folder = entry.folder, folder.hasPrefix("/") { rmdir(folder) }
    }
}
