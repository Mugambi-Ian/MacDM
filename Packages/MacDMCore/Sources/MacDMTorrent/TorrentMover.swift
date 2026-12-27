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
/// durable, read back and compared, and only then gets its name. A file that changes meanwhile is copied
/// again. The caller records what was copied before `publish` and the new place after it, which is the
/// moment at which the move counts, and `deleteSource` removes the old files. Whatever fails before that
/// moment is undone, and the old files have not been touched. After a crash, `settle` ends the move.
final class TorrentMover: Sendable {
    enum Step: Sendable, Hashable {
        case open, rename, create, copy(file: Int), sync(file: Int), verify(file: Int), publish, record, undo, delete(file: Int), unlink(file: Int), discarded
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

    private struct Copies {
        /// Each file of the metainfo as it was when it was copied, there and here. nil: not copied.
        var source: [TorrentResume.Stamp?]
        var target: [TorrentResume.Stamp?]
        var digests: [SHA256.Digest?]
        var isTemporary = false
        var hasNews = false
    }
    private let copies: Mutex<Copies>
    private static let attempts = 4

    /// `source` as the storage has it now. `target` differs in its directory, its root, or both.
    init(source: FileLayout, target: FileLayout, lengths: [Int64], cancel: CancelFlag = CancelFlag(),
         fault: @escaping @Sendable (Step) throws(StorageError) -> Void = { (_) throws(StorageError) in }, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.source = source
        self.target = target
        self.lengths = lengths
        self.cancel = cancel
        self.fault = fault
        self.progress = progress
        let none = [TorrentResume.Stamp?](repeating: nil, count: source.locations.count)
        copies = Mutex(Copies(source: none, target: none, digests: none.map { _ in nil }))
    }

    /// The old files are still there.
    var isCopy: Bool { !didRename.load(ordering: .relaxed) }
    /// What `settle` has to know after a crash.
    var copied: [TorrentResume.Stamp?] { copies.withLock { $0.source } }
    /// Somebody changed a file while it was moved, so what is known of its pieces may be wrong.
    var hasNews: Bool { copies.withLock { $0.hasNews } }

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

    /// True when one rename has put everything in its new place. False: it has to be copied.
    /// Throws with `ECANCELED` when cancelled, and with `EEXIST` when something has the new name.
    func rename() async throws(StorageError) -> Bool { try await run { () throws(StorageError) in try self.renameNow() } }

    /// Copies everything under a temporary name.
    func copy() async throws(StorageError) { try await run { () throws(StorageError) in try self.copyNow() } }

    /// Gives the copy its name. Files that have changed since are copied again before.
    /// Returns false when what `copied` says is not what was recorded any more. When it fails, `discard`.
    func publish() async throws(StorageError) -> Bool { try await run { () throws(StorageError) in try self.publishNow() } }

    /// Deletes a copy that has not got its name. Only once the record does not say any more that there is a
    /// whole copy: else what somebody else has put there would be taken for it after a crash.
    func discard() async {
        guard copies.withLock({ $0.isTemporary }) else { return }
        try? await run { () throws(StorageError) in
            self.removeCopy(try Self.open(self.target.directory))
            try self.fault(.discarded)
        }
    }

    /// False when that failed.
    func undo() async -> Bool { (try? await run { () throws(StorageError) in try self.undoNow() }) != nil }

    /// Called right before the new place is recorded.
    func willRecord() async throws(StorageError) { try await run { () throws(StorageError) in try self.fault(.record) } }

    /// Deletes the files that were copied, and folders that are empty then. What the owner put there stays.
    /// A file that was changed since is copied again first. Returns false when something could not be deleted.
    func deleteSource() async -> Bool { (try? await run { () throws(StorageError) in try self.deleteNow() }) ?? false }

    /// What a move that was interrupted by a crash has left at the new place.
    func deleteTemporary() { if let folder = try? Self.open(target.directory) { removeCopy(folder) } }

    /// Ends a move after a crash: the copy is complete and has its name, so the old files go. One that is
    /// not as it was copied goes only if it has the same bytes; otherwise it is the owner's now.
    /// Returns false when something could not be deleted and should be tried again.
    func settle(_ copied: [TorrentResume.Stamp?]) -> Bool {
        guard let from = try? Self.open(source.directory), let to = try? Self.open(target.directory) else { return false }
        var isDone = true
        for index in source.locations.indices {
            guard let old = source.components(index), let new = target.components(index) else { continue }
            Self.unlink(Self.aside(new), in: to)
            guard let stamp = Self.stamp(old, in: from) else { continue }
            guard let copy = Self.stamp(new, in: to), copy.size == stamp.size else { continue }
            // If one folder has become a link to the other, there is only one copy.
            guard !Self.isOneFile(old, from, new, to) else { continue }
            let isKnown = copied.indices.contains(index) && copied[index] == stamp
            guard isKnown || Self.isSame(old, from, new, to, stamp.size) else { continue }
            if (try? fault(.unlink(file: index))) == nil || !Self.unlink(old, in: from) { isDone = false }
        }
        Self.removeFolders(source, in: from)
        return isDone
    }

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

    func renameNow() throws(StorageError) -> Bool {
        try fault(.open)
        let from = try Self.open(source.directory)
        let to = try Self.open(target.directory)
        guard try Self.isSameVolume(from, to) else { return false }
        try fault(.rename)
        guard !cancel.isSet else { throw StorageError(code: ECANCELED, path: "") }
        guard Self.rename(source.root, from, target.root, to) else {
            if errno == EXDEV { return false }
            throw StorageError(code: errno, path: target.root)
        }
        didRename.store(true, ordering: .relaxed)
        fsync(from.descriptor)
        fsync(to.descriptor)
        progress(1)
        return true
    }

    private func copyNow() throws(StorageError) {
        let from = try Self.open(source.directory)
        let to = try Self.open(target.directory)
        try fault(.create)
        var information = stat()
        guard fstatat(to.descriptor, target.root, &information, AT_SYMLINK_NOFOLLOW) != 0 else { throw StorageError(code: EEXIST, path: target.root) }
        try checkSpace(from)
        // From an attempt that a crash has ended.
        removeCopy(to)
        copies.withLock { $0.isTemporary = true }
        do throws(StorageError) {
            if !target.isSingleFile, mkdirat(to.descriptor, temporaryRoot, 0o755) != 0 { throw StorageError(code: errno, path: target.root) }
            try copyChanged(from, to)
        } catch {
            removeCopy(to)
            throw error
        }
    }

    private func publishNow() throws(StorageError) -> Bool {
        let from = try Self.open(source.directory)
        let to = try Self.open(target.directory)
        try fault(.publish)
        guard !cancel.isSet else { throw StorageError(code: ECANCELED, path: "") }
        let before = copied
        try copyChanged(from, to)
        guard copied == before else { return false }
        guard TorrentStorage.renameExclusively(to.descriptor, temporaryRoot, to.descriptor, target.root)
        else { throw StorageError(code: errno, path: target.root) }
        copies.withLock { $0.isTemporary = false }
        fsync(to.descriptor)
        return true
    }

    private static func rename(_ old: String, _ from: Folder, _ new: String, _ to: Folder) -> Bool {
        TorrentStorage.renameKeepingOthers(from.descriptor, old, to.descriptor, new)
    }

    /// Copies what has not been copied as it is now, until there is nothing left.
    private func copyChanged(_ from: Folder, _ to: Folder) throws(StorageError) {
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
        for _ in 0..<Self.attempts {
            var isStable = true
            for index in source.locations.indices {
                // Files that are not wanted, or not begun, do not exist.
                guard let path = source.components(index), let new = temporary.components(index), let stamp = try Self.foundStamp(path, in: from),
                      stamp != copies.withLock({ $0.source[index] })
                else { continue }
                isStable = false
                Self.unlink(new, in: to)
                try copyFile(index, path, from, new, to, advance)
            }
            if isStable { return }
        }
        // Somebody writes to it all the time.
        throw StorageError(code: EBUSY, path: "")
    }

    /// Copies one file and compares the copy, which must not be there yet.
    private func copyFile(_ index: Int, _ path: [String], _ from: Folder, _ new: [String], _ to: Folder,
                          _ advance: (Int) throws(StorageError) -> Void) throws(StorageError) {
        let name = path.joined(separator: "/")
        let parent = try Self.folder(path.dropLast(), in: from, create: false)
        let input = openat(parent.descriptor, path[path.count - 1], O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw StorageError(code: errno, path: name) }
        let source = Folder(input)
        var information = stat()
        guard fstat(source.descriptor, &information) == 0 else { throw StorageError(code: errno, path: name) }
        guard information.st_mode & S_IFMT == S_IFREG else { throw StorageError(code: EFTYPE, path: name) }
        // From before the first byte is read: whatever changes later is noticed.
        let stamp = TorrentResume.Stamp(information)

        try fault(.copy(file: index))
        let folder = try Self.folder(new.dropLast(), in: to, create: true)
        let output = openat(folder.descriptor, new[new.count - 1], O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard output >= 0 else { throw StorageError(code: errno, path: name) }
        let copy = Folder(output)
        guard ftruncate(copy.descriptor, stamp.size) == 0 else { throw StorageError(code: errno, path: name) }
        var digest = SHA256()
        let isWhole = try Self.read(source.descriptor, stamp.size, name) { (data, offset) throws(StorageError) in
            digest.update(bufferPointer: data)
            // What was never downloaded stays a hole.
            if !Self.isZero(data) { try Self.write(copy.descriptor, data, offset, name) }
            try advance(data.count)
        }
        // It has become shorter, which its stamp will show.
        guard isWhole else { return copies.withLock { $0.source[index] = stamp } }
        // The dates and the marks of a download.
        _ = fcopyfile(source.descriptor, copy.descriptor, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR))
        try fault(.sync(file: index))
        guard fsync(copy.descriptor) == 0 else { throw StorageError(code: errno, path: name) }

        try fault(.verify(file: index))
        guard fstat(copy.descriptor, &information) == 0, Int64(information.st_size) == stamp.size else { throw StorageError(code: EIO, path: name) }
        // From the disk, not from memory.
        _ = fcntl(copy.descriptor, F_NOCACHE, 1)
        var check = SHA256()
        let isComplete = try Self.read(copy.descriptor, stamp.size, name) { (data, _) throws(StorageError) in
            check.update(bufferPointer: data)
            try advance(data.count)
        }
        let result = digest.finalize()
        guard isComplete, check.finalize() == result else { throw StorageError(code: EIO, path: name) }
        let placed = TorrentResume.Stamp(information)
        copies.withLock {
            if $0.source[index] != nil, $0.digests[index] != result { $0.hasNews = true }
            $0.source[index] = stamp
            $0.target[index] = placed
            $0.digests[index] = result
        }
    }

    private static func stamp(_ path: [String], in base: Folder) -> TorrentResume.Stamp? { try? foundStamp(path, in: base) }

    /// nil when nothing is there.
    private static func foundStamp(_ path: [String], in base: Folder) throws(StorageError) -> TorrentResume.Stamp? {
        let parent: Folder
        do { parent = try folder(path.dropLast(), in: base, create: false) } catch {
            if error.isMissing { return nil }
            throw error
        }
        var information = stat()
        guard fstatat(parent.descriptor, path[path.count - 1], &information, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw StorageError(code: errno, path: path.joined(separator: "/"))
        }
        guard information.st_mode & S_IFMT == S_IFREG else { throw StorageError(code: EFTYPE, path: path.joined(separator: "/")) }
        return TorrentResume.Stamp(information)
    }

    /// False when it is still there.
    @discardableResult
    private static func unlink(_ path: [String], in base: Folder) -> Bool {
        guard let parent = try? folder(path.dropLast(), in: base, create: false) else { return true }
        return unlinkat(parent.descriptor, path[path.count - 1], 0) == 0 || errno == ENOENT
    }

    /// Where the new copy of a file waits until it can take the place of the one before.
    private static func aside(_ path: [String]) -> [String] { Array(path.dropLast()) + [String((path.last ?? "").prefix(80)) + temporarySuffix] }

    /// Also true when that cannot be found out.
    private static func isOneFile(_ a: [String], _ from: Folder, _ b: [String], _ to: Folder) -> Bool {
        func identity(_ path: [String], _ base: Folder) -> stat? {
            guard let parent = try? folder(path.dropLast(), in: base, create: false) else { return nil }
            var information = stat()
            return fstatat(parent.descriptor, path[path.count - 1], &information, AT_SYMLINK_NOFOLLOW) == 0 ? information : nil
        }
        guard let first = identity(a, from), let second = identity(b, to) else { return true }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    private static func isSame(_ a: [String], _ from: Folder, _ b: [String], _ to: Folder, _ length: Int64) -> Bool {
        func digest(_ path: [String], _ base: Folder) -> SHA256.Digest? {
            guard let parent = try? folder(path.dropLast(), in: base, create: false) else { return nil }
            let descriptor = openat(parent.descriptor, path[path.count - 1], O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            let file = Folder(descriptor)
            var digest = SHA256()
            guard (try? read(file.descriptor, length, "", { (data, _) throws(StorageError) in digest.update(bufferPointer: data) })) == true else { return nil }
            return digest.finalize()
        }
        guard let first = digest(a, from) else { return false }
        return first == digest(b, to)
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

    /// False when the file is shorter.
    private static func read(_ descriptor: Int32, _ length: Int64, _ name: String,
                             _ body: (UnsafeRawBufferPointer, Int64) throws(StorageError) -> Void) throws(StorageError) -> Bool {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        var offset: Int64 = 0
        while offset < length {
            let count = pread(descriptor, buffer.baseAddress, Int(min(Int64(chunk), length - offset)), off_t(offset))
            if count < 0, errno == EINTR { continue }
            if count == 0 { return false }
            guard count > 0 else { throw StorageError(code: errno, path: name) }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]), offset)
            offset += Int64(count)
        }
        return true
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

    /// Files of an unfinished download may have been copied with their suffix.
    private func removeCopy(_ to: Folder) {
        let layout = temporary
        for index in layout.locations.indices { for place in layout.places(index) { Self.unlink(place, in: to) } }
        Self.removeFolders(layout, in: to)
    }

    private func deleteNow() throws(StorageError) -> Bool {
        guard !didRename.load(ordering: .relaxed) else { return true }
        for index in source.locations.indices { try fault(.delete(file: index)) }
        let from = try Self.open(source.directory), to = try Self.open(target.directory)
        var isGone = true
        for index in source.locations.indices {
            guard let path = source.components(index), let new = target.components(index) else { continue }
            if (try? delete(index, path, from, new, to)) != true { isGone = false }
        }
        Self.removeFolders(source, in: from)
        return isGone
    }

    /// Deletes a file if it is as it was copied. Otherwise it is copied once more, and takes the place of
    /// the copy, unless somebody has changed that too: then both stay.
    private func delete(_ index: Int, _ path: [String], _ from: Folder, _ new: [String], _ to: Folder) throws(StorageError) -> Bool {
        for _ in 0..<Self.attempts {
            guard let stamp = try Self.foundStamp(path, in: from) else { return true }
            let known = copies.withLock { ($0.source[index], $0.target[index]) }
            if stamp == known.0 {
                try fault(.unlink(file: index))
                return Self.unlink(path, in: from)
            }
            guard try Self.foundStamp(new, in: to) == known.1 else { return false }
            let aside = Self.aside(new)
            Self.unlink(aside, in: to)
            do throws(StorageError) {
                try copyFile(index, path, from, aside, to) { (_) throws(StorageError) in }
                let folder = try Self.folder(new.dropLast(), in: to, create: false)
                // Until it is certain that it is whole, the next turn copies it again.
                guard try Self.foundStamp(path, in: from) == copies.withLock({ $0.source[index] }) else {
                    copies.withLock { ($0.source[index], $0.target[index]) = known }
                    Self.unlink(aside, in: to)
                    continue
                }
                guard renameat(folder.descriptor, aside[aside.count - 1], folder.descriptor, new[new.count - 1]) == 0
                else { throw StorageError(code: errno, path: new.joined(separator: "/")) }
                fsync(folder.descriptor)
            } catch {
                copies.withLock { ($0.source[index], $0.target[index]) = known }
                Self.unlink(aside, in: to)
                throw error
            }
        }
        return false
    }

    /// The folders of the torrent that are empty.
    private static func removeFolders(_ layout: FileLayout, in base: Folder) {
        var folders: Set<[String]> = layout.isSingleFile ? [] : [[layout.root]]
        for index in layout.locations.indices {
            guard let path = layout.components(index) else { continue }
            for depth in 1..<max(path.count, 1) { folders.insert(Array(path[..<depth])) }
        }
        for path in folders.sorted(by: { $0.count > $1.count }) {
            guard let parent = try? folder(path.dropLast(), in: base, create: false) else { continue }
            unlinkat(parent.descriptor, path[path.count - 1], AT_REMOVEDIR)
        }
    }
}
