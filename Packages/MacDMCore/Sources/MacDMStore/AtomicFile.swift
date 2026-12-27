import Foundation
import MacDMModels
import Synchronization

/// Crash-safe replacement of a file: temporary file in the same directory, `fsync`, `rename`,
/// `fsync` of the directory (spec/02 section 4.1).
public enum AtomicFile {
    private static let counter = Atomic<UInt64>(0)

    /// `permissions` applies to the new file, for example `0o600` for secrets.
    public static func write(_ data: Data, to url: URL, permissions: UInt16 = 0o644) throws {
        let target = url.path(percentEncoded: false)
        let sequence = counter.wrappingAdd(1, ordering: .relaxed).newValue
        let temporary = "\(target).tmp-\(getpid())-\(sequence)"

        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(permissions))
        guard descriptor >= 0 else { throw POSIXError.last() }
        var renamed = false
        defer {
            close(descriptor)
            if !renamed { unlink(temporary) }
        }
        // The umask may have narrowed the mode given to `open`.
        guard fchmod(descriptor, mode_t(permissions)) == 0 else { throw POSIXError.last() }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError.last()
                }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else { throw POSIXError.last() }
        guard rename(temporary, target) == 0 else { throw POSIXError.last() }
        renamed = true

        let directory = open(url.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError.last() }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw POSIXError.last() }
    }
}

extension POSIXError {
    /// The error for the current `errno`.
    static func last() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
