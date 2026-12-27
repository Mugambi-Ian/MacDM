import Foundation
import MacDMModels
import Synchronization

/// Crash-safe replacement of a file: temporary file in the same directory, flush, `rename`,
/// flush of the directory (spec/02 section 4.1).
public enum AtomicFile {
    public enum Durability: Sendable {
        /// `fsync`: safe from a crash of the app or the system. After a power cut the previous file may be back.
        case system
        /// `F_FULLFSYNC`: also empties the cache of the drive, so that a power cut cannot undo it. Takes
        /// about 10 ms on an SSD.
        case drive
    }

    /// What the tests replace, to have a disk that is full.
    struct Disk: Sendable {
        var write: @Sendable (Int32, UnsafeRawBufferPointer) -> Int = { Darwin.write($0, $1.baseAddress, $1.count) }
        var flush: @Sendable (Int32, Durability) -> Int32 = { descriptor, durability in
            // Not every file system has it.
            if durability == .drive, fcntl(descriptor, F_FULLFSYNC) == 0 { return 0 }
            return fsync(descriptor)
        }
    }

    @TaskLocal static var disk = Disk()

    private static let counter = Atomic<UInt64>(0)

    /// `permissions` applies to the new file, for example `0o600` for secrets.
    public static func write(_ data: Data, to url: URL, permissions: UInt16 = 0o644,
                             durability: Durability = .system) throws {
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
                let written = disk.write(descriptor, UnsafeRawBufferPointer(rebasing: buffer[offset...]))
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError.last()
                }
                offset += written
            }
        }
        guard disk.flush(descriptor, durability) == 0 else { throw POSIXError.last() }
        guard rename(temporary, target) == 0 else { throw POSIXError.last() }
        renamed = true

        let directory = open(url.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError.last() }
        defer { close(directory) }
        guard disk.flush(directory, durability) == 0 else { throw POSIXError.last() }
    }
}

extension POSIXError {
    /// The error for the current `errno`.
    static func last() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
