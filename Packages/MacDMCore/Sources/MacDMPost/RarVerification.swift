import Foundation
import Synchronization
import zlib

/// Compares what bsdtar made of a RAR with the sizes and checksums in the archive's own headers, as
/// 7-Zip lists them.
enum RarVerification {
    enum Verdict: Equatable {
        /// Everything listed is there and nothing else. `unchecked` files had no CRC32 to compare,
        /// only a size.
        case correct(unchecked: Int)
        /// Two listed names are the same file on this disk, so one replaced the other.
        case collision
        case wrong
    }

    private struct FileID: Hashable {
        var device: dev_t
        var number: ino_t
    }

    /// `root` must already have been through `ExtractedTree.secure`, which makes everything readable.
    static func check(
        _ root: String, _ entries: [ArchiveEntry], progress: (Double) -> Void
    ) throws -> Verdict {
        let entries = entries.filter { !$0.isAlternateStream }
        let plain = Dictionary(
            entries.filter { isFile($0) && $0.hardLinkTarget == nil }.map { (key($0.path), $0) },
            uniquingKeysWith: { _, last in last })
        var owners: [FileID: Int] = [:]
        var names = 0
        var unchecked = 0

        // All names first: a collision explains the wrong content that it also causes.
        for (index, entry) in entries.enumerated() {
            var info = stat()
            let isThere = lstat(root + "/" + entry.path, &info) == 0
            let kind = info.st_mode & S_IFMT
            if entry.isFolder {
                guard isThere, kind == S_IFDIR else { return .wrong }
            } else if entry.isSymbolicLink {
                // A link that was left out is reported by the caller.
                guard isThere else { continue }
                guard kind == S_IFLNK, linkText(root + "/" + entry.path) == entry.linkTarget.map(key) else { return .wrong }
                names += 1
            } else {
                guard isThere, kind == S_IFREG else { return .wrong }
                names += 1
                let id = FileID(device: info.st_dev, number: info.st_ino)
                if entry.hardLinkTarget == nil {
                    if owners[id] != nil { return .collision }
                    owners[id] = index
                }
            }
        }
        guard countNames(root) == names else { return .wrong }

        let total = entries.filter(isFile).reduce(0.0) { $0 + Double($1.size) }
        var done = 0.0
        var reported = 0.0
        for entry in entries where isFile(entry) {
            // A hard link is listed without a checksum of its own; it has that of its target.
            let origin = entry.hardLinkTarget.map { plain[key($0)] } ?? entry
            guard let origin, let found = try digest(root + "/" + entry.path, advanced: { count in
                done += Double(count)
                let fraction = total > 0 ? min(done / total, 1) : 1
                if fraction - reported >= 0.01 {
                    reported = fraction
                    progress(fraction)
                }
            }), found.size == entry.size, found.size == origin.size else { return .wrong }
            if let crc = origin.crc {
                guard crc == found.crc else { return .wrong }
            } else if found.size > 0 {
                unchecked += 1
            }
        }
        return .correct(unchecked: unchecked)
    }

    static func isFile(_ entry: ArchiveEntry) -> Bool { !entry.isFolder && !entry.isSymbolicLink && !entry.isAlternateStream }

    private static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping }

    private static func linkText(_ path: String) -> String? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)).map(key)
    }

    /// Everything but folders. nil when a folder cannot be read.
    private static func countNames(_ root: String) -> Int? {
        var pending = [root]
        var count = 0
        while let folder = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
            for name in names {
                var info = stat()
                guard lstat(folder + "/" + name, &info) == 0 else { return nil }
                if info.st_mode & S_IFMT == S_IFDIR { pending.append(folder + "/" + name) } else { count += 1 }
            }
        }
        return count
    }

    /// Read in steps, never whole. nil when the file cannot be read.
    private static func digest(_ path: String, advanced: (Int) -> Void) throws -> (size: Int64, crc: UInt32)? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var sum = Sum()
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { return (sum.size, sum.crc) }
            guard count > 0 else {
                if errno == EINTR { continue }
                return nil
            }
            buffer.withUnsafeBytes { sum.add(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            advanced(count)
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var sum = Sum()
        data.withUnsafeBytes { sum.add($0) }
        return sum.crc
    }

    private struct Sum {
        var size: Int64 = 0
        var crc: UInt32 = 0

        mutating func add(_ bytes: UnsafeRawBufferPointer) {
            guard !bytes.isEmpty else { return }
            crc = UInt32(truncatingIfNeeded: crc32_z(uLong(crc), bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
            size += Int64(bytes.count)
        }
    }

    /// The contents of all files one after another, as `bsdtar -xO` prints them, checked on the way.
    /// Hard links and the links of RAR5 print nothing. For a link of RAR4, which has its target as
    /// content and so a checksum, bsdtar prints as many zeros.
    struct Stream {
        private var expected: ArraySlice<ArchiveEntry>
        private var sum = Sum()
        private var isWrong = false
        private var unchecked = 0

        init(_ entries: [ArchiveEntry]) {
            expected = entries.filter { entry in
                guard entry.size > 0, entry.hardLinkTarget == nil, !entry.isAlternateStream else { return false }
                return isFile(entry) || (entry.isSymbolicLink && (entry.crc ?? 0) != 0)
            }[...]
        }

        mutating func take(_ data: Data) {
            data.withUnsafeBytes { bytes in
                var rest = bytes[...]
                while !rest.isEmpty, !isWrong {
                    guard let entry = expected.first else {
                        isWrong = true
                        return
                    }
                    let count = Int(min(Int64(rest.count), entry.size - sum.size))
                    sum.add(UnsafeRawBufferPointer(rebasing: rest.prefix(count)))
                    rest = rest.dropFirst(count)
                    guard sum.size == entry.size else { return }
                    if entry.isSymbolicLink {
                        // Nothing to compare.
                    } else if let crc = entry.crc { isWrong = crc != sum.crc } else { unchecked += 1 }
                    sum = Sum()
                    expected.removeFirst()
                }
            }
        }

        /// How many files had only a size to compare. nil when something was wrong or missing.
        func finish() -> Int? { isWrong || !expected.isEmpty || sum.size > 0 ? nil : unchecked }
    }
}
