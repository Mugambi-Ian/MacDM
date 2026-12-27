import Foundation

public enum Category: String, Codable, Sendable, CaseIterable {
    case video, music, documents, archives, apps, images, other

    /// Folder used when "Sort into category folders" is on.
    public var folderName: String {
        switch self {
        case .video: "Video"
        case .music: "Music"
        case .documents: "Documents"
        case .archives: "Archives"
        case .apps: "Apps"
        case .images: "Images"
        case .other: "Other"
        }
    }

    /// Lowercase extensions listed for the category. Numbered archive volumes (`r00`, `001`, `z01`)
    /// are matched by `classify` but not listed here.
    public var extensions: [String] {
        switch self {
        case .video:
            ["mp4", "m4v", "mkv", "mov", "avi", "wmv", "flv", "webm", "mpg", "mpeg", "ts", "m2ts", "3gp", "vob", "ogv"]
        case .music:
            ["mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "ogg", "opus", "wma", "alac", "mid", "midi"]
        case .documents:
            ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf", "md",
             "epub", "mobi", "azw3", "csv", "odt", "ods", "odp"]
        case .archives:
            ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst", "lz", "lzma", "cab", "iso"]
        case .apps:
            ["dmg", "pkg", "app", "ipa", "exe", "msi", "deb", "rpm", "apk", "appimage", "jar"]
        case .images:
            ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "svg", "raw", "cr2",
             "nef", "arw", "psd", "ico"]
        case .other: []
        }
    }

    /// Classifies by extension, ignoring case and a trailing `.macdmpart`.
    public static func classify(fileName: String) -> Category {
        var name = fileName.lowercased()
        if name.hasSuffix(FileName.partSuffix) { name.removeLast(FileName.partSuffix.count) }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return .other }
        let ext = String(name[name.index(after: dot)...])
        return byExtension[ext] ?? (isNumberedVolume(ext) ? .archives : .other)
    }

    private static let byExtension: [String: Category] = Dictionary(
        uniqueKeysWithValues: allCases.flatMap { category in category.extensions.map { ($0, category) } })

    /// r00 to r99, 001 to 999, z01 to z99.
    private static func isNumberedVolume(_ ext: String) -> Bool {
        guard ext.utf8.count == 3 else { return false }
        if ext.hasPrefix("r") { return ext.dropFirst().isASCIIDigits }
        if ext.hasPrefix("z") { return ext.dropFirst().isASCIIDigits && ext != "z00" }
        return ext.isASCIIDigits && ext != "000"
    }
}

extension StringProtocol {
    var isASCIIDigits: Bool { !isEmpty && utf8.allSatisfy { (0x30...0x39).contains($0) } }
}
