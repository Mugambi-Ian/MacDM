import CoreServices
import Foundation
import MacDMModels

/// A failed file operation, before the session decides what it means for the job.
struct StorageError: Error, Equatable {
    var code: Int32
    /// The path below the destination folder.
    var path: String

    /// A symbolic link, or something that is not a folder or file, is in the way.
    var isObstructed: Bool { [ELOOP, ENOTDIR, EISDIR, EFTYPE].contains(code) }
    var isMissing: Bool { code == ENOENT }
    var isFull: Bool { code == ENOSPC || code == EDQUOT }
}

/// The files of one torrent. Every path is walked from the destination folder one component at a
/// time without following symbolic links (spec/13 section 4). Runs on its own serial queue: blocking
/// disk work never holds up the network.
actor TorrentStorage: QueueActor {
    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.storage", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private final class OpenFile {
        let descriptor: Int32
        let isWritable: Bool
        var lastUse = 0
        var isDirty = false
        init(descriptor: Int32, isWritable: Bool) {
            self.descriptor = descriptor
            self.isWritable = isWritable
        }
        deinit { close(descriptor) }
    }

    private static let maximumOpenFiles = 64
    private static let cacheChunk = 256 * 1024
    static let maximumCachedChunks = 64

    let geometry: PieceGeometry
    private let preallocation: TorrentPreallocation
    private(set) var layout: FileLayout
    /// False once complete: nothing is created or written then.
    private var isWritable: Bool
    private var directory: OpenFile?
    private var files: [Int: OpenFile] = [:]
    private var useCounter = 0
    /// Recently read parts of the torrent, for uploads. Only verified data is ever read for a peer,
    /// and verified data does not change, so entries need no invalidation while a layout lasts.
    private var cache: [Int64: (data: Data, use: Int)] = [:]

    init(geometry: PieceGeometry, layout: FileLayout, isWritable: Bool, preallocation: TorrentPreallocation = .sparse) {
        self.geometry = geometry
        self.preallocation = preallocation
        self.layout = layout
        self.isWritable = isWritable
    }

    // MARK: Opening

    /// Opens the destination folder and puts files where the selection wants them. Returns which
    /// files are on disk at full length.
    func prepare() throws(StorageError) -> [Bool] {
        try openDirectory()
        if isWritable, !layout.isSingleFile { _ = try folder([layout.root], create: true) }
        for index in layout.locations.indices {
            if layout.locations[index] == .pad {
                // An unwanted file that was finished before it was deselected stays where it is.
                if try size(of: [layout.root] + layout.paths[index]) != nil {
                    layout.locations[index] = .payload
                    layout.suffixed.remove(index)
                }
            } else if isWritable {
                try place(index)
            } else if let former = layout.former[index], let now = layout.components(index), try size(of: now) == nil,
                      try size(of: [layout.root] + former) != nil {
                // The rename that was recorded was never carried out.
                layout.paths[index] = former
            }
        }
        if isWritable, preallocation == .full {
            for index in layout.locations.indices where layout.locations[index] == .payload && geometry.files[index].length > 0 { _ = try file(index, create: true) }
        }
        var present: [Bool] = []
        present.reserveCapacity(layout.locations.count)
        for index in layout.locations.indices {
            guard let components = layout.components(index) else {
                present.append(true)
                continue
            }
            present.append(try size(of: components) == geometry.files[index].length)
        }
        return present
    }

    private func openDirectory() throws(StorageError) {
        let descriptor = open(layout.directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw StorageError(code: errno, path: "") }
        directory = OpenFile(descriptor: descriptor, isWritable: false)
    }

    /// Which files are at one of their places with their full length. Creates and moves nothing.
    func survey() throws(StorageError) -> [Bool] {
        try openDirectory()
        var present: [Bool] = []
        for index in layout.locations.indices {
            var isThere = layout.locations[index] == .virtual
            for place in layout.places(index) where !isThere { isThere = try size(of: place) == geometry.files[index].length }
            present.append(isThere)
        }
        return present
    }

    /// Which files are where the layout says, whatever their size.
    func found() throws(StorageError) -> [Bool] {
        zip(layout.locations.indices, try stamps()).map { layout.components($0) == nil || $1 != nil }
    }

    /// Whether the partial or final file or folder itself is there.
    func hasRoot() -> Bool {
        guard (try? openDirectory()) != nil, let directory else { return false }
        var information = stat()
        return fstatat(directory.descriptor, layout.root, &information, AT_SYMLINK_NOFOLLOW) == 0
    }

    /// Bytes free for this owner, or nil if the volume does not say.
    func availableBytes() -> Int64? {
        let url = URL(filePath: layout.directory, directoryHint: .isDirectory)
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Follows a change of the selection: bytes already on disk move between payload and pad.
    func setWanted(_ wanted: [Bool], keeping complete: Set<Int>) throws(StorageError) {
        guard isWritable, !layout.isSingleFile else { return }
        for index in layout.locations.indices where layout.locations[index] != .virtual {
            // A finished file stays where it is; it would be deleted with the pads otherwise.
            let target: FileLayout.Location = wanted[index] || complete.contains(index) ? .payload : .pad
            guard target != layout.locations[index] else { continue }
            if let open = files[index], open.isDirty { try sync(open, index) }
            files[index] = nil
            layout.locations[index] = target
            try place(index)
        }
    }

    /// Moves a file that lies at the other of its two places to where the layout wants it.
    private func place(_ index: Int) throws(StorageError) {
        guard !layout.isSingleFile, let target = layout.components(index), try size(of: target) == nil else { return }
        var found: [String]?
        for place in layout.places(index) where found == nil && place != target {
            if try size(of: place) != nil { found = place }
        }
        guard let source = found else { return }
        let from = try folder(Array(source.dropLast()), create: false)
        let to = try folder(Array(target.dropLast()), create: true)
        guard Self.renameExclusively(from.descriptor, source[source.count - 1], to.descriptor, target[target.count - 1])
        else { throw StorageError(code: errno, path: target.joined(separator: "/")) }
    }

    /// The file is complete: it gets its real name.
    func dropSuffix(_ index: Int) throws(StorageError) {
        guard isWritable, directory != nil, layout.suffixed.remove(index) != nil else { return }
        try place(index)
    }

    /// Never replaces anything. Volumes that cannot promise that in one step (exFAT) are asked first.
    static func renameExclusively(_ from: Int32, _ old: String, _ to: Int32, _ new: String) -> Bool {
        if renameatx_np(from, old, to, new, UInt32(RENAME_EXCL)) == 0 { return true }
        guard errno == ENOTSUP || errno == EINVAL else { return false }
        var information = stat()
        if fstatat(to, new, &information, AT_SYMLINK_NOFOLLOW) == 0 {
            errno = EEXIST
            return false
        }
        return renameat(from, old, to, new) == 0
    }

    // MARK: Moving

    /// One rename of the whole torrent. Nothing is read or written here meanwhile, and files that are
    /// open stay open.
    func relocate(_ mover: TorrentMover) throws(StorageError) {
    /// Like `renameExclusively`, but the file itself is not in its own way. A name that differs only in
    /// case is taken by it on most volumes; on others it can be somebody else's.
    static func renameKeepingOthers(_ from: Int32, _ old: String, _ to: Int32, _ new: String) -> Bool {
        if renameExclusively(from, old, to, new) { return true }
        guard errno == EEXIST, old != new, FileLayout.key([old]) == FileLayout.key([new]) else { return false }
        var (a, b) = (stat(), stat())
        guard fstatat(from, old, &a, AT_SYMLINK_NOFOLLOW) == 0, fstatat(to, new, &b, AT_SYMLINK_NOFOLLOW) == 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino else {
            errno = EEXIST
            return false
        }
        return renameat(from, old, to, new) == 0
    }

        for (index, file) in files where file.isDirty { try sync(file, index) }
        try mover.transferNow()
        try adopt(mover.target)
    }

    func undo(_ mover: TorrentMover) throws(StorageError) {
        try mover.undoNow()
        try adopt(mover.source)
    }

    /// The files are there as well, or only there.
    func adopt(_ target: FileLayout) throws(StorageError) {
        files = [:]
        layout.directory = target.directory
        layout.root = target.root
        try openDirectory()
    }

    /// For a storage that was not prepared.
    func openForRenaming() throws(StorageError) { if directory == nil { try openDirectory() } }

    /// Changes the last part of the path of a file. The caller has made sure that the name is free
    /// within the torrent; one that is taken on disk is an error, and nothing has changed then.
    func rename(_ index: Int, to path: [String]) throws(StorageError) {
        let before = layout
        guard let source = layout.components(index) else { return }
        layout.paths[index] = path
        layout.former[index] = nil
        guard let target = layout.components(index), target != source, try existsAt(source) else { return }
        do throws(StorageError) {
            let folder = try folder(Array(source.dropLast()), create: false)
            guard Self.renameKeepingOthers(folder.descriptor, source[source.count - 1], folder.descriptor, target[target.count - 1]) else { throw StorageError(code: errno, path: target.joined(separator: "/")) }
        } catch {
            layout = before
            throw error
        }
    }

    func hasFile(_ components: [String]) throws(StorageError) -> Bool { try size(of: components) != nil }

    /// For a torrent that is not active: the file is at `place`, which can also be among the pads.
    func rename(_ index: Int, from place: [String], to path: [String]) throws(StorageError) {
        if place.count > 1, place[1] == FileLayout.padDirectory, place != [layout.root] + layout.paths[index] { return }
        let isSuffixed = place == FileLayout.suffixed([layout.root] + layout.paths[index])
        if isSuffixed { layout.suffixed.insert(index) } else { layout.suffixed.remove(index) }
        layout.locations[index] = .payload
        try rename(index, to: path)
    }

    private func existsAt(_ components: [String]) throws(StorageError) -> Bool { try size(of: components) != nil }

    /// nil when there is nothing at the path. Anything but a regular file is an error.
    private func size(of components: [String]) throws(StorageError) -> Int64? { try stamp(of: components)?.size }

    /// One for each file of the metainfo; nil for padding and what is not there.
    func stamps() throws(StorageError) -> [TorrentResume.Stamp?] {
        try openDirectory()
        var result: [TorrentResume.Stamp?] = []
        for index in layout.locations.indices { result.append(try layout.components(index).flatMap { (path) throws(StorageError) in try stamp(of: path) }) }
        return result
    }

    private func stamp(of components: [String]) throws(StorageError) -> TorrentResume.Stamp? {
        let parent: OpenFile
        do { parent = try folder(Array(components.dropLast()), create: false) } catch {
            if error.isMissing { return nil }
            throw error
        }
        var information = stat()
        let path = components.joined(separator: "/")
        guard fstatat(parent.descriptor, components[components.count - 1], &information, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw StorageError(code: errno, path: path)
        }
        switch information.st_mode & S_IFMT {
        case S_IFREG:
            let time = information.st_mtimespec
            return .init(size: Int64(information.st_size), modified: Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec))
        case S_IFLNK: throw StorageError(code: ELOOP, path: path)
        default: throw StorageError(code: EFTYPE, path: path)
        }
    }

    /// Opens a folder below the destination, creating what is missing if asked.
    private func folder(_ components: [String], create: Bool) throws(StorageError) -> OpenFile {
        guard var current = directory else { throw StorageError(code: EBADF, path: "") }
        for (depth, name) in components.enumerated() {
            let path = components[...depth].joined(separator: "/")
            if create, mkdirat(current.descriptor, name, 0o755) != 0, errno != EEXIST { throw StorageError(code: errno, path: path) }
            let descriptor = openat(current.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw StorageError(code: errno, path: path) }
            current = OpenFile(descriptor: descriptor, isWritable: false)
        }
        return current
    }

    /// nil for padding. With `create`, makes the file, sparse and at its full length.
    private func file(_ index: Int, create: Bool) throws(StorageError) -> OpenFile? {
        useCounter += 1
        if let open = files[index], open.isWritable || !create {
            open.lastUse = useCounter
            return open
        }
        guard let components = layout.components(index) else { return nil }
        let path = components.joined(separator: "/")
        let parent = try folder(Array(components.dropLast()), create: create)
        let flags = (create ? O_RDWR | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let descriptor = openat(parent.descriptor, components[components.count - 1], flags, 0o644)
        guard descriptor >= 0 else { throw StorageError(code: errno, path: path) }
        let opened = OpenFile(descriptor: descriptor, isWritable: create)
        var information = stat()
        guard fstat(descriptor, &information) == 0 else { throw StorageError(code: errno, path: path) }
        guard information.st_mode & S_IFMT == S_IFREG else { throw StorageError(code: EFTYPE, path: path) }
        let length = geometry.files[index].length
        if create, preallocation == .full, information.st_blocks == 0, layout.locations[index] == .payload { try reserve(descriptor, length, path) }
        if create, Int64(information.st_size) != length, ftruncate(descriptor, length) != 0 {
            throw StorageError(code: errno, path: path)
        }
        if files.count >= Self.maximumOpenFiles, let oldest = files.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            if oldest.value.isDirty { try sync(oldest.value, oldest.key) }
            files[oldest.key] = nil
        }
        opened.lastUse = useCounter
        files[index] = opened
        return opened
    }

    /// Takes the space now. A volume that cannot do that gets a sparse file.
    private func reserve(_ descriptor: Int32, _ length: Int64, _ path: String) throws(StorageError) {
        guard length > 0 else { return }
        var request = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: length, fst_bytesalloc: 0)
        guard fcntl(descriptor, F_PREALLOCATE, &request) == -1, errno == ENOSPC || errno == EDQUOT else { return }
        throw StorageError(code: errno, path: path)
    }

    // MARK: Reading and writing

    /// Writes one verified piece, with one `pwrite` for each file it touches.
    /// `pwrite` calls so far.
    private(set) var writeCalls = 0
    var cachedChunks: Int { cache.count }

    func write(_ data: Data, piece: Int) throws(StorageError) {
        guard isWritable, geometry.isValid(piece), data.count == geometry.size(of: piece) else { throw StorageError(code: EINVAL, path: "") }
        var position = data.startIndex
        for span in geometry.spans(offset: geometry.offset(of: piece), length: data.count) {
            let part = data[position..<(position + span.length)]
            position += span.length
            guard let file = try file(span.file, create: true) else { continue }
            file.isDirty = true
            var done = 0
            while done < span.length {
                writeCalls += 1
                let written = part.withUnsafeBytes { buffer in
                    pwrite(file.descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(span.fileOffset) + off_t(done))
                }
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw StorageError(code: written == 0 ? EIO : errno, path: name(span.file)) }
                done += written
            }
        }
    }

    /// Reads part of a piece from disk. A file that is too short is an error.
    func read(piece: Int, offset: Int, length: Int) throws(StorageError) -> Data {
        guard geometry.contains(BlockRequest(piece: piece, offset: offset, length: length)) else { throw StorageError(code: EINVAL, path: "") }
        return try read(from: geometry.offset(of: piece) + Int64(offset), length: length)
    }

    private func read(from start: Int64, length: Int) throws(StorageError) -> Data {
        var result = Data(count: length)
        var position = 0
        for span in geometry.spans(offset: start, length: length) {
            defer { position += span.length }
            guard let file = try file(span.file, create: false) else { continue }
            var done = 0
            while done < span.length {
                let count = result.withUnsafeMutableBytes { buffer in
                    pread(file.descriptor, buffer.baseAddress! + position + done, span.length - done, off_t(span.fileOffset) + off_t(done))
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw StorageError(code: count == 0 ? ENOENT : errno, path: name(span.file)) }
                done += count
            }
        }
        return result
    }

    /// For uploads: reads whole chunks of a verified piece and keeps the recent ones.
    func readForUpload(_ block: BlockRequest) throws(StorageError) -> Data {
        guard geometry.containsServable(block) else { throw StorageError(code: EINVAL, path: "") }
        let base = geometry.offset(of: block.piece)
        let size = geometry.servableSize(of: block.piece)
        var result = Data(capacity: block.length)
        var position = block.offset
        let end = block.offset + block.length
        while position < end {
            // Chunks stay inside one piece, so that nothing unverified gets into the cache.
            let start = position - position % Self.cacheChunk
            let key = base + Int64(start)
            useCounter += 1
            let chunk: Data
            if let cached = cache[key] {
                chunk = cached.data
            } else {
                chunk = try read(from: key, length: min(Self.cacheChunk, size - start))
                if cache.count >= Self.maximumCachedChunks, let oldest = cache.min(by: { $0.value.use < $1.value.use })?.key {
                    cache[oldest] = nil
                }
            }
            cache[key] = (chunk, useCounter)
            let count = min(end - position, chunk.count - (position - start))
            result.append(chunk[(chunk.startIndex + position - start)..<(chunk.startIndex + position - start + count)])
            position += count
        }
        return result
    }

    private func name(_ file: Int) -> String { layout.components(file)?.joined(separator: "/") ?? "" }

    private func sync(_ file: OpenFile, _ index: Int) throws(StorageError) {
        guard fsync(file.descriptor) == 0 else { throw StorageError(code: errno, path: name(index)) }
        file.isDirty = false
    }

    /// After this, everything written so far survives a crash.
    func sync() throws(StorageError) {
        for (index, file) in files where file.isDirty { try sync(file, index) }
    }

    /// Returns when everything posted before has been done.
    func settle() {}

    func closeFiles() {
        files = [:]
        cache = [:]
        directory = nil
    }

    // MARK: Completion

    /// Creates empty files, deletes the pads, marks each file as downloaded, and renames the root.
    /// An existing file is never replaced: the name gets a number. Returns the final path.
    func finish(name: String, magnet: String) throws(StorageError) -> String {
        // The owner's own files, or ours after a crash, which were complete from the start.
        if !isWritable { return layout.rootPath }
        for (index, file) in geometry.files.enumerated() where layout.locations[index] == .payload && file.length == 0 {
            _ = try self.file(index, create: true)
        }
        // Every byte of it is right, but there are more.
        for (index, file) in geometry.files.enumerated() where layout.locations[index] == .payload {
            guard let components = layout.components(index), let size = try size(of: components), size > file.length else { continue }
            files[index] = nil
            _ = try self.file(index, create: true)
        }
        try sync()
        files = [:]
        cache = [:]
        for index in layout.suffixed.sorted() { try dropSuffix(index) }
        if !layout.isSingleFile { try removePads() }
        for index in layout.locations.indices where layout.locations[index] == .payload {
            // Kept but unwanted files that are not there are fine.
            guard let file = try existing(index) else { continue }
            try mark(file, index: index, magnet: magnet)
        }

        guard let directory else { throw StorageError(code: EBADF, path: "") }
        var final = name
        var attempt = 0
        while layout.root != final, !Self.renameExclusively(directory.descriptor, layout.root, directory.descriptor, final) {
            attempt += 1
            guard errno == EEXIST, attempt < 1_000 else { throw StorageError(code: errno, path: final) }
            final = FileName.deduplicated(name, in: URL(filePath: layout.directory, directoryHint: .isDirectory))
        }
        fsync(directory.descriptor)
        layout.root = final
        isWritable = false
        return layout.rootPath
    }

    private func existing(_ index: Int) throws(StorageError) -> OpenFile? {
        do { return try file(index, create: false) } catch {
            if error.isMissing { return nil }
            throw error
        }
    }

    private func removePads() throws(StorageError) {
        let pads: OpenFile
        do { pads = try folder([layout.root, FileLayout.padDirectory], create: false) } catch {
            if error.isMissing { return }
            throw error
        }
        for index in layout.locations.indices { unlinkat(pads.descriptor, String(index), 0) }
        let root = try folder([layout.root], create: false)
        // What somebody else has put there stays, and is no reason to fail.
        guard unlinkat(root.descriptor, FileLayout.padDirectory, AT_REMOVEDIR) == 0 || errno == ENOTEMPTY else {
            throw StorageError(code: errno, path: FileLayout.padDirectory)
        }
    }

    /// Quarantine and where-froms (spec/09 section 3). The origin is the bare magnet link: tracker
    /// addresses can contain passkeys. Volumes that cannot store them are no reason to fail.
    private func mark(_ file: OpenFile, index: Int, magnet: String) throws(StorageError) {
        var url = URL(filePath: layout.directory, directoryHint: .isDirectory)
        for component in layout.components(index) ?? [] { url.append(path: component, directoryHint: .notDirectory) }
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "MacDM",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineDataURLKey as String: URL(string: magnet) as Any,
        ]
        try? url.setResourceValues(values)
        if let list = try? PropertyListSerialization.data(fromPropertyList: [magnet], format: .binary, options: 0) {
            _ = list.withUnsafeBytes {
                fsetxattr(file.descriptor, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, $0.count, 0, 0)
            }
        }
    }

    // MARK: Deleting

    /// Deletes the partial download: only files this torrent describes, then the folders left empty.
    /// Anything else the owner put there stays.
    func deletePartial() {
        guard isWritable, layout.root.hasSuffix(FileName.partSuffix) else { return }
        // A piece still on its way from the hash check must not bring a file back.
        isWritable = false
        files = [:]
        cache = [:]
        if directory == nil {
            let descriptor = open(layout.directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { return }
            directory = OpenFile(descriptor: descriptor, isWritable: false)
        }
        guard let directory else { return }
        if layout.isSingleFile {
            unlinkat(directory.descriptor, layout.root, 0)
            return
        }
        try? removePads()
        var folders: Set<[String]> = [[layout.root]]
        for index in layout.locations.indices where layout.locations[index] != .virtual {
            let components = [layout.root] + layout.paths[index]
            for place in layout.places(index) {
                guard let parent = try? folder(Array(place.dropLast()), create: false) else { continue }
                unlinkat(parent.descriptor, place[place.count - 1], 0)
            }
            for depth in 1..<components.count { folders.insert(Array(components[..<depth])) }
        }
        for components in folders.sorted(by: { $0.count > $1.count }) {
            guard let parent = try? folder(Array(components.dropLast()), create: false) else { continue }
            unlinkat(parent.descriptor, components[components.count - 1], AT_REMOVEDIR)
        }
    }
}
