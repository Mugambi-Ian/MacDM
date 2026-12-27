import CryptoKit
import Foundation
import MacDMModels
import Synchronization

/// Set to stop a long file operation at its next step.
final class CancelFlag: Sendable {
    private let value = Atomic(false)
    var isSet: Bool { value.load(ordering: .relaxed) }
    func set() { value.store(true, ordering: .relaxed) }
}

/// Moves the files of a torrent, or gives its top level another name (spec/13 section 20.12).
///
/// On the same volume this is one rename. Otherwise everything is copied under a temporary name, made
/// durable, read back and compared, and only then gets its name. The caller then records the new place
/// (`TorrentResume`), which is the moment at which the move counts, and `deleteSource` removes the old
/// files. Whatever fails before that moment is undone, and the old files have not been touched.
final class TorrentMover: Sendable {
    enum Step: Sendable, Hashable {
        case open, rename, create, copy(file: Int), sync(file: Int), verify(file: Int), publish, record, undo, delete(file: Int)
    }

    static let temporarySuffix = ".macdmmove"
    private static let chunk = 1 << 20

    let source: FileLayout
    let target: FileLayout
    private let lengths: [Int64]
    private let cancel: CancelFlag
    private let progress: @Sendable (Double) -> Void
    /// Tests make single steps fail.
    private let fault: @Sendable (Step) throws(StorageError) -> Void
    private let didRename = Atomic(false)

    /// `source` as the storage has it now. `target` differs in its directory, its root, or both.
    init(source: FileLayout, target: FileLayout, lengths: [Int64], cancel: CancelFlag = CancelFlag(),
         fault: @escaping @Sendable (Step) throws(StorageError) -> Void = { (_) throws(StorageError) in }, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.source = source
        self.target = target
        self.lengths = lengths
        self.cancel = cancel
        self.fault = fault
        self.progress = progress
    }

    private static let queue = DispatchQueue(label: "local.macdm.torrent.move", qos: .utility, attributes: .concurrent)

    private func run<T: Sendable>(_ work: @escaping @Sendable () throws(StorageError) -> T) async throws(StorageError) -> T {
        let result: Result<T, StorageError> = await withCheckedContinuation { continuation in
            Self.queue.async {
                do throws(StorageError) { continuation.resume(returning: .success(try work())) } catch { continuation.resume(returning: .failure(error)) }
            }
        }
        return try result.get()
    }

    /// Whether one rename is enough.
    func isOnOneVolume() async throws(StorageError) -> Bool {
        try await run { () throws(StorageError) in
            try self.fault(.open)
            return try Self.isSameVolume(try Self.open(self.source.directory), try Self.open(self.target.directory))
        }
    }

    private static func isSameVolume(_ from: Folder, _ to: Folder) throws(StorageError) -> Bool {
        var (a, b) = (stat(), stat())
        guard fstat(from.descriptor, &a) == 0, fstat(to.descriptor, &b) == 0 else { throw StorageError(code: errno, path: "") }
        return a.st_dev == b.st_dev
    }

    /// Puts the files in their new place and leaves the old ones, unless one rename did it all.
    /// Throws with `ECANCELED` when cancelled, and with `EEXIST` when something has the new name.
    func transfer() async throws(StorageError) { try await run { () throws(StorageError) in try self.transferNow() } }

    /// False when that failed.
    func undo() async -> Bool { (try? await run { () throws(StorageError) in try self.undoNow() }) != nil }

    /// Called right before the new place is recorded.
    func willRecord() throws(StorageError) { try fault(.record) }

    /// Deletes the files that were copied, and folders that are empty then. What the owner put there stays.
    /// Returns false when something could not be deleted.
    func deleteSource() async -> Bool { (try? await run { () throws(StorageError) in try self.deleteNow() }) ?? false }

    /// What a move that was interrupted by a crash has left at the new place.
    func deleteTemporary() { if let folder = try? Self.open(target.directory) { removeCopy(folder) } }

    // MARK: Folders

    /// Closes its descriptor with the last reference.
    private final class Folder: Sendable {
        let descriptor: Int32
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }
    }

    private static func open(_ path: String) throws(StorageError) -> Folder {
        let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw StorageError(code: errno, path: "") }
        return Folder(descriptor)
    }

    private static func folder(_ components: some Collection<String>, in base: Folder, create: Bool) throws(StorageError) -> Folder {
        var current = base
        for name in components {
            if create, mkdirat(current.descriptor, name, 0o755) != 0, errno != EEXIST { throw StorageError(code: errno, path: name) }
            let descriptor = openat(current.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw StorageError(code: errno, path: name) }
            current = Folder(descriptor)
        }
        return current
    }

    private var temporaryRoot: String { target.root + Self.temporarySuffix }
    private var temporary: FileLayout {
        var layout = target
        layout.root = temporaryRoot
        return layout
    }

    // MARK: Moving

    func transferNow() throws(StorageError) {
        try fault(.open)
        let from = try Self.open(source.directory)
        let to = try Self.open(target.directory)
        if try Self.isSameVolume(from, to) {
            try fault(.rename)
            guard !cancel.isSet else { throw StorageError(code: ECANCELED, path: "") }
            if Self.rename(source.root, from, target.root, to) {
                didRename.store(true, ordering: .relaxed)
                fsync(from.descriptor)
                fsync(to.descriptor)
                progress(1)
                return
            }
            guard errno == EXDEV else { throw StorageError(code: errno, path: target.root) }
        }
        do throws(StorageError) {
            try copy(from, to)
            try fault(.publish)
            guard !cancel.isSet else { throw StorageError(code: ECANCELED, path: "") }
            guard TorrentStorage.renameExclusively(to.descriptor, temporaryRoot, to.descriptor, target.root)
            else { throw StorageError(code: errno, path: target.root) }
            fsync(to.descriptor)
        } catch {
            removeCopy(to)
            throw error
        }
    }

    /// A name that differs only in case is taken by the file itself on most volumes.
    private static func rename(_ old: String, _ from: Folder, _ new: String, _ to: Folder) -> Bool {
        if TorrentStorage.renameExclusively(from.descriptor, old, to.descriptor, new) { return true }
        guard errno == EEXIST, old != new, TorrentStorage.isSameName([old], [new]) else { return false }
        var (a, b) = (stat(), stat())
        guard fstatat(from.descriptor, old, &a, AT_SYMLINK_NOFOLLOW) == 0, fstatat(to.descriptor, new, &b, AT_SYMLINK_NOFOLLOW) == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino
        else {
            errno = EEXIST
            return false
        }
        return renameat(from.descriptor, old, to.descriptor, new) == 0
    }

    private func copy(_ from: Folder, _ to: Folder) throws(StorageError) {
        try fault(.create)
        var information = stat()
        guard fstatat(to.descriptor, target.root, &information, AT_SYMLINK_NOFOLLOW) != 0 else { throw StorageError(code: EEXIST, path: target.root) }
        try checkSpace(from)
        // From an attempt that a crash has ended.
        removeCopy(to)
        if !target.isSingleFile, mkdirat(to.descriptor, temporaryRoot, 0o755) != 0 { throw StorageError(code: errno, path: target.root) }
        let total = max(1, lengths.reduce(0, +) * 2)
        var done: Int64 = 0
        var last = 0.0
        func advance(_ bytes: Int) throws(StorageError) {
            guard !cancel.isSet else { throw StorageError(code: ECANCELED, path: "") }
            done += Int64(bytes)
            let fraction = min(1, Double(done) / Double(total))
            if fraction - last >= 0.005 {
                last = fraction
                progress(fraction)
            }
        }
        for index in source.locations.indices {
            guard let path = source.components(index), let new = temporary.components(index) else { continue }
            let name = path.joined(separator: "/")
            let parent: Folder
            do { parent = try Self.folder(path.dropLast(), in: from, create: false) } catch {
                if error.isMissing { continue }
                throw error
            }
            let input = openat(parent.descriptor, path[path.count - 1], O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            // Files that are not wanted, or not begun, do not exist.
            if input < 0, errno == ENOENT { continue }
            guard input >= 0 else { throw StorageError(code: errno, path: name) }
            let source = Folder(input)
            guard fstat(source.descriptor, &information) == 0 else { throw StorageError(code: errno, path: name) }
            guard information.st_mode & S_IFMT == S_IFREG else { throw StorageError(code: EFTYPE, path: name) }
            let length = Int64(information.st_size)

            try fault(.copy(file: index))
            let folder = try Self.folder(new.dropLast(), in: to, create: true)
            let output = openat(folder.descriptor, new[new.count - 1], O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard output >= 0 else { throw StorageError(code: errno, path: name) }
            let copy = Folder(output)
            guard ftruncate(copy.descriptor, length) == 0 else { throw StorageError(code: errno, path: name) }
            var digest = SHA256()
            try Self.read(source.descriptor, length, name) { (data, offset) throws(StorageError) in
                digest.update(bufferPointer: data)
                // What was never downloaded stays a hole.
                if !Self.isZero(data) { try Self.write(copy.descriptor, data, offset, name) }
                try advance(data.count)
            }
            // The dates and the marks of a download.
            _ = fcopyfile(source.descriptor, copy.descriptor, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR))
            try fault(.sync(file: index))
            guard fsync(copy.descriptor) == 0 else { throw StorageError(code: errno, path: name) }

            try fault(.verify(file: index))
            guard fstat(copy.descriptor, &information) == 0, Int64(information.st_size) == length else { throw StorageError(code: EIO, path: name) }
            // From the disk, not from memory.
            _ = fcntl(copy.descriptor, F_NOCACHE, 1)
            var check = SHA256()
            try Self.read(copy.descriptor, length, name) { (data, _) throws(StorageError) in
                check.update(bufferPointer: data)
                try advance(data.count)
            }
            guard check.finalize() == digest.finalize() else { throw StorageError(code: EIO, path: name) }
        }
    }

    private func checkSpace(_ from: Folder) throws(StorageError) {
        let volume = URL(filePath: target.directory, directoryHint: .isDirectory)
        guard let available = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity, available > 0 else { return }
        var needed: Int64 = 0
        for index in source.locations.indices {
            guard let path = source.components(index), let parent = try? Self.folder(path.dropLast(), in: from, create: false) else { continue }
            var information = stat()
            if fstatat(parent.descriptor, path[path.count - 1], &information, AT_SYMLINK_NOFOLLOW) == 0 {
                // Holes are not copied.
                needed += min(Int64(information.st_size), Int64(information.st_blocks) * 512)
            }
        }
        guard needed <= Int64(available) else { throw StorageError(code: ENOSPC, path: "") }
    }

    private static func isZero(_ data: UnsafeRawBufferPointer) -> Bool {
        guard let start = data.baseAddress, data.count > 0 else { return true }
        return data[0] == 0 && memcmp(start, start + 1, data.count - 1) == 0
    }

    private static func read(_ descriptor: Int32, _ length: Int64, _ name: String,
                             _ body: (UnsafeRawBufferPointer, Int64) throws(StorageError) -> Void) throws(StorageError) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        var offset: Int64 = 0
        while offset < length {
            let count = pread(descriptor, buffer.baseAddress, Int(min(Int64(chunk), length - offset)), off_t(offset))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw StorageError(code: count == 0 ? EIO : errno, path: name) }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]), offset)
            offset += Int64(count)
        }
    }

    private static func write(_ descriptor: Int32, _ data: UnsafeRawBufferPointer, _ offset: Int64, _ name: String) throws(StorageError) {
        var done = 0
        while done < data.count {
            let count = pwrite(descriptor, data.baseAddress! + done, data.count - done, off_t(offset) + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw StorageError(code: count == 0 ? EIO : errno, path: name) }
            done += count
        }
    }

    // MARK: Undoing and deleting

    /// The new place could not be recorded: everything is as it was before. When even that fails the
    /// files are at the new place.
    func undoNow() throws(StorageError) {
        try fault(.undo)
        let to = try Self.open(target.directory)
        if didRename.load(ordering: .relaxed) {
            let from = try Self.open(source.directory)
            guard Self.rename(target.root, to, source.root, from) else { throw StorageError(code: errno, path: source.root) }
            return
        }
        guard TorrentStorage.renameExclusively(to.descriptor, target.root, to.descriptor, temporaryRoot)
        else { throw StorageError(code: errno, path: target.root) }
        removeCopy(to)
    }

    private func removeCopy(_ to: Folder) { _ = Self.remove(temporary, in: to) }

    private func deleteNow() throws(StorageError) -> Bool {
        guard !didRename.load(ordering: .relaxed) else { return true }
        for index in source.locations.indices { try fault(.delete(file: index)) }
        return Self.remove(source, in: try Self.open(source.directory))
    }

    /// Only files that the torrent describes, then the folders left empty.
    private static func remove(_ layout: FileLayout, in base: Folder) -> Bool {
        var isGone = true
        var folders: Set<[String]> = layout.isSingleFile ? [] : [[layout.root]]
        for index in layout.locations.indices {
            guard let path = layout.components(index) else { continue }
            for depth in 1..<max(path.count, 1) { folders.insert(Array(path[..<depth])) }
            guard let parent = try? folder(path.dropLast(), in: base, create: false) else { continue }
            if unlinkat(parent.descriptor, path[path.count - 1], 0) != 0, errno != ENOENT { isGone = false }
        }
        for path in folders.sorted(by: { $0.count > $1.count }) {
            guard let parent = try? folder(path.dropLast(), in: base, create: false) else { continue }
            unlinkat(parent.descriptor, path[path.count - 1], AT_REMOVEDIR)
        }
        return isGone
    }
}
