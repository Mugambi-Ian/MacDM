import Foundation

/// The only way this module opens a file of HyperDM or of a browser: `O_RDONLY`, regular files only.
final class ReadOnlyFile: Sendable {
    struct Failure: Error {
        var code: Int32
    }

    /// What must not change while a file is being used.
    struct Identity: Equatable {
        var device: dev_t
        var inode: ino_t
        var size: Int64
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int

        var modified: Date { Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanoseconds) / 1e9) }
    }

    let descriptor: Int32

    init(path: String, followSymbolicLink: Bool = false) throws {
        // A NUL would silently cut the path short.
        guard !path.utf8.contains(0) else { throw Failure(code: EINVAL) }
        // O_NONBLOCK: opening a pipe must not hang.
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymbolicLink ? 0 : O_NOFOLLOW)
        let descriptor = open(path, flags)
        guard descriptor >= 0 else { throw Failure(code: errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw Failure(code: EFTYPE)
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    func identity() throws -> Identity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
        return Identity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                        modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// Exactly `count` bytes, or throws.
    func read(at offset: Int64, count: Int) throws -> [UInt8] { try Self.read(descriptor, at: offset, count: count) }

    /// The whole file, or throws `EFBIG` when it is longer than `limit`.
    func readAll(limit: Int) throws -> Data {
        var result = Data()
        while true {
            let chunk = try Self.readSome(descriptor, at: Int64(result.count), count: min(1 << 20, limit + 1 - result.count))
            if chunk.isEmpty { return result }
            result.append(contentsOf: chunk)
            guard result.count <= limit else { throw Failure(code: EFBIG) }
        }
    }

    static func read(_ descriptor: Int32, at offset: Int64, count: Int) throws -> [UInt8] {
        var result = try readSome(descriptor, at: offset, count: count)
        while result.count < count {
            let more = try readSome(descriptor, at: offset + Int64(result.count), count: count - result.count)
            guard !more.isEmpty else { throw Failure(code: EIO) }
            result += more
        }
        return result
    }

    /// At most `count` bytes; empty at the end of the file.
    func readSome(at offset: Int64, count: Int) throws -> [UInt8] { try Self.readSome(descriptor, at: offset, count: count) }

    /// Empty at the end of the file.
    private static func readSome(_ descriptor: Int32, at offset: Int64, count: Int) throws -> [UInt8] {
        var code: Int32 = 0
        let result = [UInt8](unsafeUninitializedCapacity: count) { buffer, used in
            var length: Int
            repeat { length = pread(descriptor, buffer.baseAddress, count, offset) } while length < 0 && errno == EINTR
            if length < 0 { code = errno }
            used = max(length, 0)
        }
        guard code == 0 else { throw Failure(code: code) }
        return result
    }
}
