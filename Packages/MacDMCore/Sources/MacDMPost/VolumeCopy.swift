import Foundation
import Synchronization

/// Copies a file's bytes to another volume, off the concurrency threads because it may take minutes.
enum VolumeCopy {
    enum Failure: Error, Equatable {
        case cancelled
        /// `errno`
        case system(Int32)
    }

    private static let chunk = 4 * 1_048_576

    /// `target` must not exist, and does not afterwards unless this succeeds. On return the bytes are
    /// on the disk, not only in its cache.
    static func run(from source: URL, to target: URL,
                    progress: @escaping @Sendable (Double) -> Void) async throws(Failure) {
        let isCancelled = Mutex(false)
        let result: Result<Void, Failure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Result { () throws(Failure) in
                        try copy(from: source.path(percentEncoded: false), to: target.path(percentEncoded: false),
                                 isCancelled: { isCancelled.withLock { $0 } }, progress: progress)
                    })
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
        try result.get()
    }

    private static func copy(from source: String, to target: String, isCancelled: () -> Bool,
                             progress: (Double) -> Void) throws(Failure) {
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw .system(errno) }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0 else { throw .system(errno) }
        let output = open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard output >= 0 else { throw .system(errno) }
        var isDone = false
        defer {
            close(output)
            if !isDone { unlink(target) }
        }

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { throw .system(ENOMEM) }
        var copied: Int64 = 0
        while true {
            if isCancelled() { throw .cancelled }
            let count = read(input, base, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw .system(errno)
            }
            var written = 0
            while written < count {
                let result = write(output, base + written, count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw .system(errno)
                }
                written += result
            }
            copied += Int64(count)
            if info.st_size > 0 { progress(min(1, Double(copied) / Double(info.st_size))) }
        }
        guard copied == info.st_size else { throw .system(EIO) }
        guard fsync(output) == 0 else { throw .system(errno) }
        isDone = true
    }
}
