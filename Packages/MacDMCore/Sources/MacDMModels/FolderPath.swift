import Foundation

/// Paths of the folders that downloads are saved in, as plain text: nothing here looks at the disk.
public enum FolderPath {
    /// Without `.`, `..`, doubled or trailing slashes.
    public static func clean(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        return standard.isEmpty ? "/" : standard
    }

    /// `path` is `folder` or somewhere below it.
    public static func isInside(_ path: String, _ folder: String) -> Bool {
        let path = clean(path), folder = clean(folder)
        return path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// Where `path` is once the folder `old` is called `new`. nil when it was not in that folder.
    public static func moved(_ path: String, from old: String, to new: String) -> String? {
        let cleaned = clean(path), old = clean(old)
        guard isInside(cleaned, old) else { return nil }
        return clean(new) + cleaned.dropFirst(old.count)
    }

    /// One name of a folder, as the owner typed it. nil when it cannot be one.
    public static func name(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = FileName.sanitise(trimmed)
        guard !trimmed.isEmpty, name == trimmed, name != ".", name != ".." else { return nil }
        return name
    }

    /// Folders whose name others rely on: those of macOS, a whole disk, everything above the home
    /// folder, and `needed` (where new downloads are saved, and the like) with what is above it.
    public static func isKept(_ path: String, home: String, needed: [String] = []) -> Bool {
        let path = clean(path), home = clean(home)
        let parts = path.split(separator: "/")
        if parts.count < 2 { return true }
        if parts.count == 2, parts[0] == "Volumes" { return true }
        if isInside(home, path) { return true }
        let own = ["Applications", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public"]
        if own.contains(where: { path == home + "/" + $0 }) || isInside(path, home + "/Library") { return true }
        return needed.contains { $0.hasPrefix("/") && isInside($0, path) }
    }
}
