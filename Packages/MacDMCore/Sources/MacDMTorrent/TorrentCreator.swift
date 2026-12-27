import CryptoKit
import Foundation
import MacDMModels
import Synchronization

/// Makes torrents (spec/13 section 20.13). What the info-hash covers depends only on the names, the
/// contents and the recipe, so that the same input always gives the same torrent.
public enum TorrentCreator {
    /// What would go in. Lists the folder; reads no file.
    public static func summary(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary {
        let plan = try await offQueue { () throws(TorrentCreationError) in try Plan(recipe) }
        return TorrentRecipeSummary(name: plan.name, fileCount: plan.files.count, totalBytes: plan.totalBytes, pieceLength: plan.pieceLength,
                                    pieceCount: plan.pieceCount)
    }

    /// Reads and hashes everything, on as many threads as there are fast cores. Cancelling the task stops
    /// it within a megabyte. `progress`: 0...1, about a hundred times.
    public static func create(_ recipe: TorrentRecipe, now: Date = .now, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> CreatedTorrent {
        let plan = try await offQueue { () throws(TorrentCreationError) in try Plan(recipe) }
        let hasher = Hasher(plan, progress)
        let isCancelled = hasher.isCancelled
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<min(fastCores, plan.pieceCount) { group.addTask { try await offQueue { () throws(TorrentCreationError) in try hasher.work() } } }
                do { try await group.waitForAll() } catch {
                    isCancelled.set()
                    try Task.checkCancellation()
                    throw error
                }
            }
        } onCancel: { isCancelled.set() }
        try Task.checkCancellation()
        return try await offQueue { () throws(TorrentCreationError) in try hasher.finish(now) }
    }

    static let queue = DispatchQueue(label: "local.macdm.torrent.create", qos: .userInitiated, attributes: .concurrent)

    private static func offQueue<T: Sendable>(_ work: @escaping @Sendable () throws(TorrentCreationError) -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in queue.async { continuation.resume(with: Result { try work() }) } }
    }

    /// Performance cores; all of them where there is only one kind.
    static let fastCores: Int = {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.logicalcpu", &count, &size, nil, 0) == 0, count > 0 else { return ProcessInfo.processInfo.activeProcessorCount }
        return Int(count)
    }()
}

extension TorrentCreator {
    /// The files in the order of the torrent, and where each lies in its byte stream.
    struct Plan: Sendable {
        struct File: Sendable {
            /// As in the torrent: the name alone for a single file.
            var path: [String]
            var url: String
            var length: Int64
            var modified: timespec
            var offset: Int64 = 0
        }

        let recipe: TorrentRecipe
        let name: String
        let isSingleFile: Bool
        private(set) var files: [File]
        let totalBytes: Int64
        let pieceLength: Int64
        /// Of the stream, with the gaps that let each file begin with a piece. Only version 1 has none.
        let streamLength: Int64
        var isAligned: Bool { recipe.version != .v1 }
        var pieceCount: Int { Int((streamLength + pieceLength - 1) / pieceLength) }

        init(_ recipe: TorrentRecipe) throws(TorrentCreationError) {
            self.recipe = recipe
            guard recipe.trackers.joined().allSatisfy(Metainfo.isTracker) else { throw .invalidTracker }
            guard Metainfo.cleanWebSeeds(recipe.webSeeds).count == Set(recipe.webSeeds).count else { throw .invalidWebSeed }
            var root = recipe.source.path(percentEncoded: false)
            while root.count > 1, root.hasSuffix("/") { root.removeLast() }
            var information = stat()
            // The item that was picked may be a link; what is below it may not.
            guard recipe.source.isFileURL, stat(root, &information) == 0 else { throw .sourceMissing }
            name = (root as NSString).lastPathComponent
            try Self.check(name)
            isSingleFile = information.st_mode & S_IFMT == S_IFREG
            var found: [File] = []
            if isSingleFile {
                found = [File(path: [name], url: root, length: Int64(information.st_size), modified: information.st_mtimespec)]
            } else {
                guard information.st_mode & S_IFMT == S_IFDIR else { throw .sourceMissing }
                try Self.list(root, [], recipe.includesHiddenFiles, name.utf8.count, &found)
            }
            found.sort { a, b in a.path.lexicographicallyPrecedes(b.path) { $0.utf8.lexicographicallyPrecedes($1.utf8) } }
            var total: Int64 = 0
            for file in found {
                guard file.length <= Metainfo.maximumTotal - total else { throw .tooLarge }
                total += file.length
            }
            guard total > 0 else { throw .empty }
            totalBytes = total
            pieceLength = recipe.pieceLength ?? TorrentRecipe.automaticPieceLength(total)
            guard TorrentRecipe.pieceLengths.contains(pieceLength) else { throw .invalidPieceLength }
            var offset: Int64 = 0
            for index in found.indices {
                if recipe.version != .v1, found[index].length > 0 { offset += (pieceLength - offset % pieceLength) % pieceLength }
                found[index].offset = offset
                offset += found[index].length
            }
            streamLength = offset
            files = found
            guard (streamLength + pieceLength - 1) / pieceLength <= Int64(FileTree.maximumPieces) else { throw .tooLarge }
        }

        /// What readers of the torrent make of a name: MacDM takes points off its start.
        static func read(_ name: String) -> String { String(name.drop { $0 == "." }) }

        private static func check(_ name: String) throws(TorrentCreationError) {
            let plain = read(name)
            guard (try? Metainfo.component(Data(plain.utf8))) == plain else { throw .invalidName(name) }
        }

        /// Links and special files are left out. Names are taken byte for byte.
        private static func list(_ folder: String, _ parent: [String], _ hidden: Bool, _ bytes: Int, _ found: inout [File]) throws(TorrentCreationError) {
            guard parent.count < BencodeDecoder.maximumDepth - 5 else { throw .invalidName(parent.last ?? "") }
            guard let directory = opendir(folder) else { throw .cannotRead(parent.last ?? (folder as NSString).lastPathComponent) }
            defer { closedir(directory) }
            while let entry = readdir(directory) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
                guard name != ".", name != "..", hidden || !name.hasPrefix(".") else { continue }
                let path = folder + "/" + name
                var information = stat()
                guard lstat(path, &information) == 0 else { throw .cannotRead(name) }
                let size = bytes + 1 + name.utf8.count
                switch information.st_mode & S_IFMT {
                case S_IFDIR:
                    try check(name)
                    try list(path, parent + [name], hidden, size, &found)
                case S_IFREG:
                    try check(name)
                    guard size <= Metainfo.maximumPathBytes else { throw .invalidName(name) }
                    guard found.count < Metainfo.maximumFiles else { throw .tooManyFiles }
                    found.append(File(path: parent + [name], url: path, length: Int64(information.st_size), modified: information.st_mtimespec))
                default: continue
                }
            }
        }
    }

    /// Shared by the threads that hash. Each takes the next piece until none is left.
    final class Hasher: Sendable {
        private static let chunk = 1 << 20

        let isCancelled = CancelFlag()
        private let plan: Plan
        private let progress: @Sendable (Double) -> Void
        private let next = Atomic(0)
        /// Indexes of the files that are not empty.
        private let filled: [Int]
        private struct Results {
            var sha1: [Insecure.SHA1.Digest?]
            var nodes: [Hash32?]
            var done: Int64 = 0
            var reported = 0.0
        }
        private let results: Mutex<Results>

        init(_ plan: Plan, _ progress: @escaping @Sendable (Double) -> Void) {
            self.plan = plan
            self.progress = progress
            filled = plan.files.indices.filter { plan.files[$0].length > 0 }
            results = Mutex(Results(sha1: Array(repeating: nil, count: plan.pieceCount), nodes: Array(repeating: nil, count: plan.pieceCount)))
        }

        func work() throws(TorrentCreationError) {
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunk, alignment: 16_384)
            defer { buffer.deallocate() }
            var open: (index: Int, descriptor: Int32)?
            defer { if let open { close(open.descriptor) } }
            while true {
                let piece = next.wrappingAdd(1, ordering: .relaxed).oldValue
                guard piece < plan.pieceCount else { return }
                try hash(piece, buffer, &open)
            }
        }

        /// The first file that reaches into the stream at `offset` or later, as a position in `filled`.
        private func firstFile(at offset: Int64) -> Int {
            var low = 0, high = filled.count
            while low < high {
                let middle = (low + high) / 2
                let file = plan.files[filled[middle]]
                if file.offset + file.length > offset { high = middle } else { low = middle + 1 }
            }
            return low
        }

        private func hash(_ piece: Int, _ buffer: UnsafeMutableRawBufferPointer, _ open: inout (index: Int, descriptor: Int32)?) throws(TorrentCreationError) {
            let start = Int64(piece) * plan.pieceLength
            let end = min(start + plan.pieceLength, plan.streamLength)
            let version = plan.recipe.version
            var sha1 = Insecure.SHA1()
            var leaves: [Hash32] = []
            var position = start
            var cursor = firstFile(at: start)
            while position < end {
                guard cursor < filled.count else { break }
                let index = filled[cursor]
                let file = plan.files[index]
                guard file.offset < end else { break }
                // Between two files there are zeros.
                position = max(position, file.offset)
                if open?.index != index {
                    if let open { close(open.descriptor) }
                    open = nil
                    let descriptor = Darwin.open(file.url, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
                    guard descriptor >= 0 else { throw .cannotRead(file.path.last ?? "") }
                    open = (index, descriptor)
                }
                let descriptor = open?.descriptor ?? -1
                let stop = min(end, file.offset + file.length)
                while position < stop {
                    guard !isCancelled.isSet else { throw .cannotRead("") }
                    let wanted = Int(min(Int64(Self.chunk), stop - position))
                    var filled = 0
                    while filled < wanted {
                        let count = pread(descriptor, buffer.baseAddress! + filled, wanted - filled, off_t(position - file.offset) + off_t(filled))
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else { throw count == 0 ? .changed(file.path.last ?? "") : .cannotRead(file.path.last ?? "") }
                        filled += count
                    }
                    let data = UnsafeRawBufferPointer(rebasing: buffer[..<wanted])
                    if version != .v2 { sha1.update(bufferPointer: data) }
                    if version != .v1 {
                        for block in stride(from: 0, to: wanted, by: PieceGeometry.blockSize) {
                            var hasher = SHA256()
                            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: data[block..<min(block + PieceGeometry.blockSize, wanted)]))
                            leaves.append(Hash32(hasher.finalize()))
                        }
                    }
                    position += Int64(wanted)
                    report(wanted)
                }
                if version == .hybrid, position < end { sha1.update(data: Data(count: Int(end - position))) }
                if version != .v1 { break }
                cursor += 1
            }
            var node: Hash32?
            if version != .v1 {
                // In a file longer than a piece, short pieces are filled up; a short file has a small tree.
                let isLong = plan.files[filled[firstFile(at: start)]].length > plan.pieceLength
                node = MerkleTree(leaves, width: isLong ? Int(plan.pieceLength) / PieceGeometry.blockSize : nil).root
            }
            let digest = version == .v2 ? nil : sha1.finalize()
            results.withLock {
                $0.sha1[piece] = digest
                $0.nodes[piece] = node
            }
        }

        private func report(_ count: Int) {
            let fraction: Double? = results.withLock {
                $0.done += Int64(count)
                let fraction = Double($0.done) / Double(plan.totalBytes)
                guard fraction - $0.reported >= 0.01 || $0.done == plan.totalBytes else { return nil }
                $0.reported = fraction
                return fraction
            }
            if let fraction { progress(fraction) }
        }

        // MARK: Putting it together

        func finish(_ now: Date) throws(TorrentCreationError) -> CreatedTorrent {
            // Written to while it was read: the hashes would fit no version of it.
            for file in plan.files {
                var information = stat()
                guard stat(file.url, &information) == 0, Int64(information.st_size) == file.length,
                      information.st_mtimespec.tv_sec == file.modified.tv_sec, information.st_mtimespec.tv_nsec == file.modified.tv_nsec
                else { throw .changed(file.path.last ?? "") }
            }
            let recipe = plan.recipe
            var info: [Data: Bencode] = [:]
            func set(_ key: String, _ value: Bencode, _ dictionary: inout [Data: Bencode]) { dictionary[Data(key.utf8)] = value }
            set("name", .string(plan.name), &info)
            set("piece length", .integer(plan.pieceLength), &info)
            if recipe.isPrivate { set("private", .integer(1), &info) }
            if !recipe.sourceTag.isEmpty { set("source", .string(recipe.sourceTag), &info) }

            let (digests, nodes) = results.withLock { ($0.sha1, $0.nodes) }
            if recipe.version != .v2 {
                var pieces = Data(capacity: digests.count * 20)
                for digest in digests { if let digest { pieces.append(contentsOf: digest) } }
                set("pieces", .bytes(pieces), &info)
                if plan.isSingleFile { set("length", .integer(plan.totalBytes), &info) } else { set("files", .list(fileList()), &info) }
            }
            var top: [Data: Bencode] = [:]
            if recipe.version != .v1 {
                set("meta version", .integer(2), &info)
                let (tree, layers) = fileTree(nodes)
                set("file tree", tree, &info)
                set("piece layers", .dictionary(layers), &top)
            }
            set("info", .dictionary(info), &top)
            let trackers = Metainfo.cleanTiers(recipe.trackers)
            if let first = trackers.first?.first {
                set("announce", .string(first), &top)
                if trackers.joined().count > 1 { set("announce-list", .list(trackers.map { .list($0.map(Bencode.string)) }), &top) }
            }
            if !recipe.webSeeds.isEmpty { set("url-list", .list(Metainfo.cleanWebSeeds(recipe.webSeeds).map(Bencode.string)), &top) }
            if !recipe.comment.isEmpty { set("comment", .string(recipe.comment), &top) }
            set("created by", .string("MacDM"), &top)
            set("creation date", .integer(Int64(now.timeIntervalSince1970)), &top)

            let data = Bencode.dictionary(top).encoded()
            // Read back as anybody else would. What is too large for that is no use to anyone.
            guard data.count <= BencodeDecoder.metainfoLimit else { throw .tooLarge }
            let metainfo: Metainfo
            do throws(EngineError) { metainfo = try Metainfo(torrentFile: data) } catch {
                // Two names that differ only in case, or the like.
                if case .unsafePath = error { throw .invalidName(plan.name) }
                throw .tooLarge
            }
            var state = metainfo.state()
            guard state.files.map(\.path) == plan.files.map({ $0.path.map(Plan.read) }) else { throw .invalidName(plan.name) }
            // As they are called on this Mac.
            for index in state.files.indices { state.files[index].path = plan.files[index].path }
            return CreatedTorrent(name: plan.name, data: data, state: state, magnet: Self.magnet(state, plan.name))
        }

        private func fileList() -> [Bencode] {
            var list: [Bencode] = []
            var end: Int64 = 0
            func entry(_ length: Int64, _ path: [String], _ attribute: String? = nil) {
                var values: [Data: Bencode] = [Data("length".utf8): .integer(length), Data("path".utf8): .list(path.map(Bencode.string))]
                if let attribute { values[Data("attr".utf8)] = .string(attribute) }
                list.append(.dictionary(values))
            }
            for file in plan.files {
                if file.offset > end { entry(file.offset - end, [".pad", String(file.offset - end)], "p") }
                entry(file.length, file.path)
                end = file.offset + file.length
            }
            return list
        }

        private final class Folder {
            var values: [Data: Bencode] = [:]
            var folders: [Data: Folder] = [:]
            var bencode: Bencode { .dictionary(values.merging(folders.mapValues(\.bencode)) { a, _ in a }) }
        }

        private func fileTree(_ nodes: [Hash32?]) -> (tree: Bencode, layers: [Data: Bencode]) {
            let top = Folder()
            var layers: [Data: Bencode] = [:]
            var height = 0
            while Int64(PieceGeometry.blockSize) << height < plan.pieceLength { height += 1 }
            for file in plan.files {
                var values: [Data: Bencode] = [Data("length".utf8): .integer(file.length)]
                if file.length > 0 {
                    let first = Int(file.offset / plan.pieceLength)
                    let count = Int((file.length + plan.pieceLength - 1) / plan.pieceLength)
                    let layer = nodes[first..<(first + count)].compactMap { $0 }
                    let root = count == 1 ? layer[0] : MerkleTree(layer, base: height).root
                    values[Data("pieces root".utf8)] = .bytes(root.data)
                    if count > 1 { layers[root.data] = .bytes(Hash32.joined(layer)) }
                }
                var folder = top
                for name in file.path.dropLast() {
                    let key = Data(name.utf8)
                    let child = folder.folders[key] ?? Folder()
                    folder.folders[key] = child
                    folder = child
                }
                folder.values[Data((file.path.last ?? "").utf8)] = .dictionary([Data(): .dictionary(values)])
            }
            return (top.bencode, layers)
        }

        /// With name and trackers, unlike `plainMagnet`: it is made to be given away.
        private static func magnet(_ state: TorrentState, _ name: String) -> String {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
            return state.plainMagnet + "&dn=" + escape(name) + state.trackers.joined().map { "&tr=" + escape($0) }.joined()
                + state.webSeeds.map { "&ws=" + escape($0) }.joined()
        }
    }
}
