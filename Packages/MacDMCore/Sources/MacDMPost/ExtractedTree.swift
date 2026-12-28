import Foundation

/// The last check on what an extractor made, before it gets its name (spec/09 section 5.4 step 4).
enum ExtractedTree {
    /// What the walk came upon. None of it reaches outside any more once the walk is over.
    struct Findings: Equatable, Sendable {
        /// Links that pointed outside, which were removed. Paths are below the root.
        var removedLinks: [String] = []
        /// Files that also have a name outside.
        var shared: [String] = []
        /// What could not be given the archive's quarantine mark.
        var unmarked: [String] = []
        var unreadable: [String] = []

        var isClean: Bool { removedLinks.isEmpty && shared.isEmpty && unmarked.isEmpty && unreadable.isEmpty }

        /// For the owner, naming the first of each kind.
        var warnings: [String] {
            func more(_ paths: [String]) -> String { paths.count > 1 ? " So are \(paths.count - 1) more." : "" }
            var lines: [String] = []
            if let first = removedLinks.first {
                lines.append("Links that pointed outside the folder were removed: \(removedLinks.count). The first was “\(first)”.")
            }
            if let first = shared.first {
                lines.append("“\(first)” is also linked from outside the extracted folder.\(more(shared))")
            }
            if let first = unmarked.first {
                lines.append("“\(first)” could not be marked as downloaded from the internet.\(more(unmarked))")
            }
            if let first = unreadable.first {
                lines.append("“\(first)” could not be looked at.\(more(unreadable))")
            }
            return lines
        }
    }

    /// True when nothing under `root` reached outside or went unmarked. See `examine`.
    static func secure(_ root: URL, quarantine mark: Data?) -> Bool { examine(root, quarantine: mark).isClean }

    /// Walks everything under `root` without following links. A link that points out is removed.
    /// Special files are removed, set-id bits, access lists and locks cleared, and everything is
    /// given the archive's quarantine mark. Files are never removed: what is wrong with one is
    /// reported, for the owner to decide.
    static func examine(_ root: URL, quarantine mark: Data?) -> Findings {
        let top = root.path(percentEncoded: false).trimmingSuffix("/")
        var findings = Findings()
        guard let real = realPath(top) else {
            findings.unreadable.append(root.lastPathComponent)
            return findings
        }
        func name(_ path: String) -> String { path == top ? root.lastPathComponent : String(path.dropFirst(top.count + 1)) }
        var seen: [UInt64: (found: Int, links: Int, path: String)] = [:]
        var pending = [top]
        func quarantine(_ path: String) {
            if let mark, !Quarantine.write(mark, to: path) { findings.unmarked.append(name(path)) }
        }
        unlock(top)
        quarantine(top)

        while let folder = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
                findings.unreadable.append(name(folder))
                continue
            }
            for entry in names {
                let path = folder + "/" + entry
                var info = stat()
                guard lstat(path, &info) == 0 else {
                    findings.unreadable.append(name(path))
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    unlock(path)
                    // A folder the owner could not open would hide its contents and outlive clean-up.
                    chmod(path, (info.st_mode & 0o777) | 0o700)
                    quarantine(path)
                    pending.append(path)
                case S_IFREG:
                    unlock(path)
                    chmod(path, (info.st_mode & 0o777) | 0o600)
                    quarantine(path)
                    if info.st_nlink > 1 {
                        seen[info.st_ino, default: (0, Int(info.st_nlink), name(path))].found += 1
                    }
                case S_IFLNK:
                    if !points(path, inside: real) {
                        unlink(path)
                        findings.removedLinks.append(name(path))
                    }
                default:
                    unlink(path)
                }
            }
        }
        // More links than were found inside: the same file also has a name outside.
        findings.shared = seen.values.filter { $0.links > $0.found }.map(\.path).sorted()
        return findings
    }

    /// An archive can bring access lists and locks that forbid marking or deleting its files.
    private static func unlock(_ path: String) {
        var info = stat()
        if lstat(path, &info) == 0 { lchflags(path, info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)) }
        guard let empty = acl_init(1) else { return }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        acl_set_link_np(path, ACL_TYPE_EXTENDED, empty)
    }

    /// Bytes in the files under `root`. Links are not followed, and a file with two names counts once.
    static func size(_ root: String) -> Int64 {
        var pending = [root]
        var total = Int64(0)
        var linked = Set<UInt64>()
        while let folder = pending.popLast() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                var info = stat()
                guard lstat(folder + "/" + name, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: pending.append(folder + "/" + name)
                case S_IFREG:
                    if info.st_nlink > 1, !linked.insert(info.st_ino).inserted { continue }
                    total = total.addingReportingOverflow(info.st_size).overflow ? .max : total + info.st_size
                default: break
                }
            }
        }
        return total
    }

    private static func points(_ link: String, inside root: String) -> Bool {
        if let target = realPath(link) { return target == root || target.hasPrefix(root + "/") }
        // Dangling: judged by what it says.
        guard let text = try? FileManager.default.destinationOfSymbolicLink(atPath: link), !text.hasPrefix("/"),
              let parent = realPath((link as NSString).deletingLastPathComponent) else { return false }
        var parts = parent.split(separator: "/")
        for part in text.split(separator: "/") where part != "." {
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(part)
            }
        }
        let target = "/" + parts.joined(separator: "/")
        return target.hasPrefix(root + "/")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
