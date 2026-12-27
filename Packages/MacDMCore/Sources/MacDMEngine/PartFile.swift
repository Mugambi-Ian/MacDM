import Foundation
import MacDMModels

/// The in-progress output file (spec/01 section 4.3). One descriptor, shared by every connection:
/// `pwrite` at disjoint offsets needs no lock.
struct PartFile: Sendable {
    let path: String
    private let descriptor: Int32

    struct Failure: Error, Equatable {
        var code: Int32
    }

    /// Creates `<name>.macdmpart` in `directory`, adding ` (n)` when that name is taken.
    static func create(name: String, in directory: String) throws(Failure) -> PartFile {
        let folder = URL(filePath: directory, directoryHint: .isDirectory)
        for attempt in 0...9_999 {
            let path = folder.appending(path: FileName.partFileName(for: name, attempt: attempt), directoryHint: .notDirectory)
                .path(percentEncoded: false)
            let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if descriptor >= 0 { return PartFile(path: path, descriptor: descriptor) }
            if errno != EEXIST { throw Failure(code: errno) }
        }
        throw Failure(code: EEXIST)
    }

    /// Opens an existing part file. Refuses anything that is not a regular file with our suffix.
    static func openExisting(_ path: String) throws(Failure) -> PartFile {
        guard isPartPath(path) else { throw Failure(code: EINVAL) }
        let descriptor = open(path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure(code: errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw Failure(code: EINVAL)
        }
        return PartFile(path: path, descriptor: descriptor)
    }

    static func isPartPath(_ path: String) -> Bool { path.hasPrefix("/") && path.hasSuffix(FileName.partSuffix) }

    /// Deletes a part file, and nothing else.
    static func delete(_ path: String) {
        var info = stat()
        guard isPartPath(path), lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        unlink(path)
    }

    var size: Int64? {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? Int64(info.st_size) : nil
    }

    func setSize(_ size: Int64) throws(Failure) {
        guard ftruncate(descriptor, size) == 0 else { throw Failure(code: errno) }
    }

    /// Writes everything or reports why not. `written` counts the bytes that did reach the file.
    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) -> (written: Int, failure: Failure?) {
        var written = 0
        while written < bytes.count {
            let count = pwrite(descriptor, bytes.baseAddress! + written, bytes.count - written, offset + Int64(written))
            if count > 0 {
                written += count
            } else if count == 0 {
                return (written, Failure(code: EIO))
            } else if errno != EINTR {
                return (written, Failure(code: errno))
            }
        }
        return (written, nil)
    }

    func read(_ range: Range<Int64>) -> Data? {
        var data = Data(count: Int(range.count))
        let count = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, range.lowerBound) }
        return count == data.count ? data : nil
    }

    /// Everything written so far is on the disk before anything written later. `F_BARRIERFSYNC` is
    /// `fsync` plus that ordering, which `fsync` alone does not promise on macOS.
    func sync() throws(Failure) {
        if fcntl(descriptor, F_BARRIERFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw Failure(code: errno) }
    }

    func close() { Darwin.close(descriptor) }
}

/// Free space and mount state of a destination.
enum Volume {
    static func freeSpace(_ directory: String) -> Int64? {
        let url = URL(filePath: directory, directoryHint: .isDirectory)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The "important usage" figure is 0 on volumes that do not support it.
        return [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)].compactMap(\.self).max()
    }

    static func exists(_ directory: String) -> Bool {
        var info = stat()
        return stat(directory, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// True for a missing folder on a disk that is not connected, as opposed to a deleted folder.
    static func isUnmounted(_ directory: String) -> Bool {
        let parts = directory.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Volumes" else { return false }
        return !exists("/Volumes/\(parts[1])")
    }
}
