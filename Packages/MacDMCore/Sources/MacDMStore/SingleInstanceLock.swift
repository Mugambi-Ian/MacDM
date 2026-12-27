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
    }

    deinit { close(descriptor) }
}
