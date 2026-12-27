import Foundation

/// The last check on what an extractor made, before it gets its name (spec/09 section 5.4 step 4).
enum ExtractedTree {
    /// Walks everything under `root` without following links. Returns false when something reaches
    /// outside: a link that points out, or a file that is also linked from elsewhere. Special files
    /// are removed, set-id bits cleared, and everything is given the archive's quarantine mark.
    static func secure(_ root: URL, quarantine mark: Data?) -> Bool {
        let top = root.path(percentEncoded: false).trimmingSuffix("/")
        guard let real = realPath(top) else { return false }
        var seen: [UInt64: (found: Int, links: Int)] = [:]
        var pending = [top]
        var isContained = true
        if let mark { _ = Quarantine.write(mark, to: top) }

        while let folder = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
                isContained = false
                continue
            }
            for name in names {
                let path = folder + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else {
                    isContained = false
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    // A folder the owner could not open would hide its contents and outlive clean-up.
                    chmod(path, (info.st_mode & 0o777) | 0o700)
                    if let mark { _ = Quarantine.write(mark, to: path) }
                    pending.append(path)
                case S_IFREG:
                    chmod(path, (info.st_mode & 0o777) | 0o600)
                    if let mark { _ = Quarantine.write(mark, to: path) }
                    if info.st_nlink > 1 {
                        seen[info.st_ino, default: (0, Int(info.st_nlink))].found += 1
                    }
                case S_IFLNK:
                    if !points(path, inside: real) {
                        unlink(path)
                        isContained = false
                    }
                default:
                    unlink(path)
                }
            }
        }
        // More links than were found inside: the same file also has a name outside.
        if seen.values.contains(where: { $0.links > $0.found }) { isContained = false }
        return isContained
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
