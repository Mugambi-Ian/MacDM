import Foundation
import MacDMModels

/// The advisory `flock` that keeps a second copy from running. Released on `deinit` or exit.
public final class SingleInstanceLock: Sendable {
    private let descriptor: Int32

    /// nil when another process holds the lock.
    public init?(paths: AppPaths) throws {
        try StoreFiles.prepareDataDirectory(paths)
        // O_CLOEXEC: a child such as ffmpeg must not keep the lock after MacDM has gone.
        let descriptor = open(paths.lockFile.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError.last() }
        self.descriptor = descriptor
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK { return nil }
            throw POSIXError.last()
        }
        // For the copy that comes second; the lock itself does not depend on it.
        let text = Array("\(getpid())\n".utf8)
        if ftruncate(descriptor, 0) == 0 { _ = pwrite(descriptor, text, text.count, 0) }
    }

    /// The process that last took the lock. It says nothing about whether it still runs.
    public static func holder(paths: AppPaths) -> pid_t? {
        guard let handle = try? FileHandle(forReadingFrom: paths.lockFile) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 32),
              let pid = pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        return pid > 1 ? pid : nil
    }

    deinit { close(descriptor) }
}
