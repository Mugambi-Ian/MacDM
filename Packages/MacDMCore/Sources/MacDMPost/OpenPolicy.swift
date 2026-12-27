import Foundation
import UniformTypeIdentifiers

/// "Open" after a download must never run anything (spec/09 section 6.1). Only documents and media
/// of known kinds are opened; everything else is shown in Finder instead.
enum OpenPolicy {
    /// Kinds that are data whatever else they also conform to.
    private static let allowed: [UTType] = [
        .audiovisualContent, .image, .pdf, .plainText, .spreadsheet, .presentation, .epub, .rtf, .zip,
    ]
    private static let refused: [UTType] = [
        .executable, .application, .script, .sourceCode, .diskImage, .bundle, .package, .html, .svg,
    ]
    private static let refusedExtensions: Set<String> = [
        "action", "app", "applescript", "command", "csv", "dmg", "docm", "dotm", "fileloc", "img", "inetloc", "iso",
        "jar", "jnlp", "mobileconfig", "mpkg", "pkg", "potm", "pptm", "prefpane", "scpt", "scptd", "shortcut",
        "svg", "terminal", "tool", "url", "webloc", "workflow", "xlam", "xlsm", "xltm",
    ]
    private static let documents: Set<String> = ["doc", "docx", "odt", "pages", "numbers", "key"]

    static func mayOpen(_ file: URL) -> Bool {
        var info = stat()
        guard lstat(file.path(percentEncoded: false), &info) == 0 else { return false }
        let ext = file.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            // A plain folder opens in Finder. A package would be launched or installed.
            let isPackage = (try? file.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? true
            return !isPackage && !refusedExtensions.contains(ext)
        case S_IFREG:
            guard info.st_mode & 0o111 == 0, !startsLikeAProgram(file), !refusedExtensions.contains(ext),
                  let type, !refused.contains(where: type.conforms) else { return false }
            return documents.contains(ext) || allowed.contains(where: type.conforms)
        default:
            return false
        }
    }

    /// `#!`, Mach-O, or a universal binary, whatever the name claims.
    private static func startsLikeAProgram(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return true }
        defer { try? handle.close() }
        let head = [UInt8]((try? handle.read(upToCount: 4)) ?? Data())
        if head.starts(with: Array("#!".utf8)) { return true }
        let magics: [[UInt8]] = [
            [0xfe, 0xed, 0xfa, 0xce], [0xfe, 0xed, 0xfa, 0xcf], [0xce, 0xfa, 0xed, 0xfe], [0xcf, 0xfa, 0xed, 0xfe],
            [0xca, 0xfe, 0xba, 0xbe],
        ]
        return magics.contains(head)
    }
}
