import Foundation

/// File-name rules shared by the engine, the importer, and post-processing.
public enum FileName {
    public static let partSuffix = ".macdmpart"
    public static let fallback = "download"
    public static let maximumBytes = 255

    /// Makes an untrusted name safe to use as one path component (spec/01 section 2 step 5):
    /// `/` and `:` become `-`; control characters are removed; spaces and dots are trimmed at both
    /// ends; the result is at most 255 UTF-8 bytes with its extension kept. Never empty.
    /// Text-direction overrides are removed too, because they can disguise an extension.
    public static func sanitise(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar {
            case "/", ":": scalars.append("-")
            case "\u{202A}"..."\u{202E}", "\u{2066}"..."\u{2069}", "\u{2028}", "\u{2029}": continue
            default:
                if scalar.properties.generalCategory != .control { scalars.append(scalar) }
            }
        }
        let trimmed = trim(String(scalars))
        return fit(trimmed.isEmpty ? fallback : trimmed, extra: "")
    }

    /// `name.ext`, then `name (1).ext`, `name (2).ext`... Multi-part suffixes stay whole:
    /// `x.part01.rar` becomes `x (1).part01.rar`.
    public static func deduplicated(_ name: String, isTaken: (String) -> Bool) -> String {
        if !isTaken(name) { return name }
        for number in 1...99_999 {
            let candidate = fit(name, extra: " (\(number))")
            if !isTaken(candidate) { return candidate }
        }
        return fit(name, extra: " (\(UUID().uuidString))")
    }

    /// Compares ignoring case, as the default macOS volume format does.
    public static func deduplicated(_ name: String, in existing: Set<String>) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        return deduplicated(name) { taken.contains($0.lowercased()) }
    }

    /// Checks the directory on disk. Advisory only: callers must still create files with `O_EXCL`
    /// or `RENAME_EXCL` to be safe against races.
    public static func deduplicated(_ name: String, in directory: URL) -> String {
        deduplicated(name) { candidate in
            var info = stat()
            // lstat, so that a dangling symbolic link counts as taken.
            return lstat(directory.appending(path: candidate, directoryHint: .notDirectory).path(percentEncoded: false), &info) == 0
        }
    }

    /// `<name>.macdmpart`, or `<name> (n).macdmpart`. A very long name is shortened so that the
    /// part file itself still fits in 255 bytes.
    public static func partFileName(for name: String, attempt: Int = 0) -> String {
        let suffix = (attempt > 0 ? " (\(attempt))" : "") + partSuffix
        return truncate(name, toBytes: maximumBytes - suffix.utf8.count) + suffix
    }

    /// Splits off the extension, or the whole multi-part suffix (`.part01.rar`, `.7z.001`).
    /// The suffix includes its leading dot; it is empty when there is no extension.
    public static func split(_ name: String) -> (stem: String, suffix: String) {
        if let member = ArchiveSet.identify(fileName: name) {
            var stem = member.base
            if member.style == .sevenZipNNN { stem.removeLast(3) }
            if member.style == .zipNNN { stem.removeLast(4) }
            return (stem, String(name.dropFirst(stem.count)))
        }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex
        else { return (name, "") }
        let suffix = name[dot...]
        // A long tail or one with spaces is prose, not an extension.
        guard suffix.utf8.count <= 33, !suffix.contains(" ") else { return (name, "") }
        return (String(name[..<dot]), String(suffix))
    }

    // MARK: -

    private static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }

    /// `stem + extra + suffix`, shortening the stem so the whole fits.
    private static func fit(_ name: String, extra: String) -> String {
        let (stem, suffix) = split(name)
        let tail = extra + suffix
        guard stem.utf8.count + tail.utf8.count > maximumBytes else { return stem + tail }
        let shortened = trim(truncate(stem, toBytes: maximumBytes - tail.utf8.count))
        return (shortened.isEmpty ? fallback : shortened) + tail
    }

    /// Cuts between characters, or between scalars when the first character alone is too long.
    private static func truncate(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var used = 0
        for character in text {
            used += character.utf8.count
            if used > limit { break }
            result.append(character)
        }
        guard result.isEmpty else { return result }
        used = 0
        for scalar in text.unicodeScalars {
            used += scalar.utf8.count
            if used > limit { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}
