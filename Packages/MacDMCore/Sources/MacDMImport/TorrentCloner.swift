import Foundation
import MacDMModels

/// Clones what another app has of an unfinished torrent into a partial download of MacDM's own. The
/// client checks every piece of it before it is used, so nothing here has to be believed.
struct TorrentCloner {
    var hooks: ImportHooks

    /// What was made, to take it back.
    struct Made {
        var path: String
        /// A folder that was not there before.
        var folder: String?

        func delete() {
            try? FileManager.default.removeItem(atPath: path)
            // Only while it is empty.
            if let folder { rmdir(folder) }
        }
    }

    private static let limit = "This disk cannot clone files, and MacDM does not make full copies of torrents"

    func clone(_ partial: OtherAppResolver.Partial, for job: Job, progress: @Sendable (Double) -> Void) async throws -> Made {
        let folder = job.destinationDirectory
        var made = Made(path: "")
        if !Self.isFolder(folder) {
            guard mkdir(folder, 0o755) == 0 else { throw AdoptionRefusal(reason: "Its folder is not there") }
            made.folder = folder
        }
        do {
            guard hooks.supportsCloning(folder) else { throw AdoptionRefusal(reason: Self.limit) }
            for attempt in 0..<1_000 {
                let path = folder + "/" + FileName.partFileName(for: job.name, attempt: attempt)
                if let file = partial.files.first, file.path.isEmpty {
                    guard try copy(file.source, to: path) else { continue }
                } else {
                    guard mkdir(path, 0o755) == 0 else {
                        if errno == EEXIST { continue }
                        throw AdoptionRefusal(reason: "Its folder cannot be written to")
                    }
                }
                made.path = path
                break
            }
            guard !made.path.isEmpty else { throw AdoptionRefusal(reason: "Its folder cannot be written to") }
            for (index, file) in partial.files.enumerated() where !file.path.isEmpty {
                if index % 64 == 0 {
                    try Task.checkCancellation()
                    progress(Double(index) / Double(partial.files.count))
                    await Task.yield()
                }
                let target = made.path + "/" + file.path.joined(separator: "/")
                try? FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                // Two names that differ only in how they are written.
                guard try copy(file.source, to: target) else { throw AdoptionRefusal.unreadable }
            }
            return made
        } catch {
            if !made.path.isEmpty { made.delete() } else if let folder = made.folder { rmdir(folder) }
            throw error
        }
    }

    /// False when there is something at `target` already.
    private func copy(_ source: String, to target: String) throws -> Bool {
        guard let file = try? ReadOnlyFile(path: source) else { throw AdoptionRefusal.unreadable }
        switch hooks.clone(file.descriptor, target) {
        case 0: break
        case EEXIST: return false
        case ENOTSUP, EXDEV: throw AdoptionRefusal(reason: Self.limit)
        case ENOSPC, EDQUOT: throw AdoptionRefusal.noSpace
        case let code: throw AdoptionRefusal(reason: "Its files could not be cloned (error \(code))")
        }
        // A clone takes over the original's permissions, which may not allow writing, and the lock of Finder,
        // under which it could not even be deleted.
        var info = stat()
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if lstat(target, &info) == 0, info.st_flags & locks != 0 { lchflags(target, info.st_flags & ~locks) }
        guard fchmodat(AT_FDCWD, target, 0o644, AT_SYMLINK_NOFOLLOW) == 0 else {
            unlink(target)
            throw AdoptionRefusal.unreadable
        }
        return true
    }

    private static func isFolder(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}
