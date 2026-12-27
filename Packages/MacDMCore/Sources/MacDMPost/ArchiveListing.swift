import Foundation

/// One entry as an extractor lists it.
struct ArchiveEntry: Sendable, Equatable {
    var path: String
    var size: Int64 = 0
    var isSymbolicLink = false
    /// nil for a symbolic link: the listing did not give the target.
    var linkTarget: String?
    var hardLinkTarget: String?

    // Only 7-Zip's listing fills in the rest.

    var isFolder = false
    var isEncrypted = false
    /// As 7-Zip writes it, such as `m0:17` or `v6:m5:128K`.
    var method = ""
    /// Of the unpacked content, from the archive's headers.
    var crc: UInt32?
    /// RAR5: stored as "the same as that other file".
    var isFileCopy = false
    /// An NTFS stream beside a file, which has no counterpart here.
    var isAlternateStream = false

    /// RAR: put in the archive as it is, without compression.
    var isStored: Bool { method.split(whereSeparator: { $0 == ":" || $0 == " " }).contains("m0") }
}

/// Reading what the tools print, and deciding whether an archive may be extracted at all.
enum ArchiveListing {
    static let maximumEntries = 100_000

    /// `7zz l -slt`.
    static func parseSevenZip(_ text: String) -> [ArchiveEntry]? {
        var entries: [ArchiveEntry] = []
        var current: ArchiveEntry?
        var inEntries = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = line.hasSuffix("\r") ? line.dropLast() : line
            if line == "----------" {
                inEntries = true
                continue
            }
            guard inEntries, let equals = line.range(of: " =") else { continue }
            let key = line[..<equals.lowerBound]
            var value = line[equals.upperBound...]
            if value.first == " " { value = value.dropFirst() }
            switch key {
            case "Path":
                if let current { entries.append(current) }
                guard entries.count < maximumEntries else { return nil }
                current = ArchiveEntry(path: String(value))
            case "Size": current?.size = max(0, Int64(value) ?? 0)
            case "Folder": current?.isFolder = value == "+"
            case "Encrypted": current?.isEncrypted = value == "+"
            case "Method": current?.method = String(value)
            case "CRC": current?.crc = UInt32(value, radix: 16)
            case "Copy Link" where !value.isEmpty: current?.isFileCopy = true
            case "Alternate Stream": current?.isAlternateStream = value == "+"
            case "Attributes", "Mode":
                if value.split(separator: " ").contains(where: isLinkMode) { current?.isSymbolicLink = true }
            case "Symbolic Link" where !value.isEmpty:
                current?.isSymbolicLink = true
                current?.linkTarget = String(value)
            case "Hard Link" where !value.isEmpty: current?.hardLinkTarget = String(value)
            default: break
            }
        }
        if let current { entries.append(current) }
        return entries
    }

    private static func isLinkMode(_ token: Substring) -> Bool {
        token.count == 10 && token.first == "l" && token.dropFirst().allSatisfy { "rwxsStT-".contains($0) }
    }

    /// `bsdtar --numeric-owner -tvf`. nil when a line cannot be read with certainty.
    static func parseTar(_ text: String) -> [ArchiveEntry]? {
        var entries: [ArchiveEntry] = []
        let pattern = /^(\S)\S{9,10}\s+\d+\s+\d+\s+\d+\s+(\d+)\s+\S+\s+\d+\s+\S+ (.+)$/
        for line in text.split(separator: "\n") {
            guard entries.count < maximumEntries, let match = String(line).wholeMatch(of: pattern) else { return nil }
            var entry = ArchiveEntry(path: String(match.3), size: Int64(match.2) ?? 0)
            let separator = match.1 == "l" ? " -> " : match.1 == "h" ? " link to " : nil
            if let separator {
                let parts = entry.path.components(separatedBy: separator)
                // A name that holds the separator itself cannot be told from its target.
                guard parts.count == 2 else { return nil }
                entry.path = parts[0]
                if match.1 == "l" {
                    entry.isSymbolicLink = true
                    entry.linkTarget = parts[1]
                } else {
                    entry.hardLinkTarget = parts[1]
                }
            }
            entries.append(entry)
        }
        return entries
    }

    /// `lsar -j`.
    static func parseLsar(_ data: Data) -> [ArchiveEntry]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contents = object["lsarContents"] as? [[String: Any]], contents.count <= maximumEntries else { return nil }
        return contents.map { item in
            var entry = ArchiveEntry(path: item["XADFileName"] as? String ?? "",
                                     size: max(0, (item["XADFileSize"] as? NSNumber)?.int64Value ?? 0))
            if (item["XADIsLink"] as? NSNumber)?.boolValue == true {
                entry.isSymbolicLink = true
                entry.linkTarget = item["XADLinkDestination"] as? String
            }
            if (item["XADIsHardLink"] as? NSNumber)?.boolValue == true {
                entry.isSymbolicLink = false
                entry.hardLinkTarget = item["XADLinkDestination"] as? String ?? "/"
            }
            return entry
        }
    }

    /// True when any entry would put something outside the folder it is extracted into: an absolute
    /// path, `..`, a link that points out, or an entry that is written through a link.
    static func isHostile(_ entries: [ArchiveEntry]) -> Bool {
        var links: [String: String] = [:]
        for entry in entries where entry.isSymbolicLink {
            guard let target = entry.linkTarget, let parts = components(entry.path), !parts.isEmpty else { return true }
            links[parts.joined(separator: "/")] = target
        }
        for entry in entries {
            guard let parts = components(entry.path) else { return true }
            for count in stride(from: 1, to: parts.count, by: 1)
            where links[parts.prefix(count).joined(separator: "/")] != nil {
                return true
            }
            if let target = entry.hardLinkTarget, !stays(target, from: [], links: links) { return true }
            if entry.isSymbolicLink, let target = entry.linkTarget,
               !stays(target, from: Array(parts.dropLast()), links: links) { return true }
        }
        return false
    }

    /// The path's components as the file system will compare them (letter case and Unicode form do
    /// not count). nil for an absolute path or one with `..`. A backslash counts as a separator,
    /// since some tools read it as one.
    private static func components(_ path: String) -> [String]? {
        guard !path.hasPrefix("/"), !path.hasPrefix("\\"), !path.utf8.contains(0) else { return nil }
        var result: [String] = []
        for part in path.split(whereSeparator: { $0 == "/" || $0 == "\\" }) where part != "." {
            guard part != ".." else { return nil }
            result.append(fold(part))
        }
        return result
    }

    private static func fold(_ part: Substring) -> String { String(part).precomposedStringWithCanonicalMapping.lowercased() }

    /// Follows a link target from `folder`, through other links of the archive, and says whether it
    /// ever leaves the top.
    private static func stays(_ target: String, from folder: [String], links: [String: String]) -> Bool {
        guard !target.hasPrefix("/"), !target.utf8.contains(0) else { return false }
        var position = folder
        var pending = target.split(separator: "/").map(fold)[...]
        var steps = 0
        while let part = pending.popFirst() {
            steps += 1
            if steps > 1_000 { return false }
            switch part {
            case ".": continue
            case "..":
                if position.isEmpty { return false }
                position.removeLast()
            default:
                position.append(part)
                if let next = links[position.joined(separator: "/")] {
                    guard !next.hasPrefix("/") else { return false }
                    position.removeLast()
                    pending = next.split(separator: "/").map(fold)[...] + pending
                }
            }
        }
        return true
    }
}
