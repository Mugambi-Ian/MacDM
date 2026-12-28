import Foundation
import MacDMStore

/// A file that MacDM has just cloned from another program's.
enum ClonedFile {
    /// A clone takes over the original's permissions, which may not allow writing, and the lock of
    /// Finder, under which it could not even be deleted. False when it still cannot be written to.
    static func makeWritable(_ path: String) -> Bool {
        var info = stat()
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if lstat(path, &info) == 0, info.st_flags & locks != 0 { lchflags(path, info.st_flags & ~locks) }
        return fchmodat(AT_FDCWD, path, 0o644, AT_SYMLINK_NOFOLLOW) == 0
    }
}

/// What the importer asks of the system, replaceable in tests.
struct ImportHooks: Sendable {
    var now: @Sendable () -> Date = { .now }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Clones an open file to a path that must not exist. Returns 0 or an `errno` value.
    var clone: @Sendable (_ source: Int32, _ target: String) -> Int32 = { source, target in
        fclonefileat(source, AT_FDCWD, target, UInt32(CLONE_NOOWNERCOPY)) == 0 ? 0 : errno
    }
    var supportsCloning: @Sendable (_ directory: String) -> Bool = { directory in
        let url = URL(filePath: directory, directoryHint: .isDirectory)
        return (try? url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }
    var freeBytes: @Sendable (_ directory: String) -> Int64? = { directory in
        var info = statfs()
        guard statfs(directory, &info) == 0 else { return nil }
        let (bytes, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return overflow ? Int64.max : Int64(clamping: bytes)
    }
    var writeFile: @Sendable (_ data: Data, _ file: URL, _ permissions: UInt16) throws -> Void = {
        try AtomicFile.write($0, to: $1, permissions: $2)
    }
}
