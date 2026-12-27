import Foundation
import MacDMModels

enum ArchiveFormat: Sendable, Equatable {
    case zip, rar, sevenZip
    /// `tar`, plain or compressed.
    case tar
}

/// An archive on disk with all its volumes (spec/09 sections 5.1 and 5.2).
struct ArchiveSource: Sendable, Equatable {
    /// The volume the extractor is given.
    var first: URL
    /// Those present, in order.
    var volumes: [URL]
    /// Name of the folder to extract into.
    var base: String
    var format: ArchiveFormat
    /// nil for an archive in one file.
    var style: ArchiveSet.Style?
    /// The 1-based number of the first volume that is not there, as far as names can tell.
    var missingPart: Int?

    private static let tarSuffixes = [".tar", ".tar.gz", ".tgz", ".tar.bz2", ".tbz", ".tbz2", ".tar.xz", ".txz", ".tar.zst"]

    /// Whether a file of this name is something that gets extracted.
    static func isArchive(_ name: String) -> Bool {
        let lower = name.lowercased()
        if tarSuffixes.contains(where: lower.hasSuffix) || lower.hasSuffix(".7z") { return true }
        guard let member = ArchiveSet.identify(fileName: name) else { return false }
        return member.style != .genericSplit
    }

    /// The archive `file` belongs to, looking in its folder for the other volumes. nil when it is
    /// not an archive.
    static func locate(_ file: URL) -> ArchiveSource? {
        let name = file.lastPathComponent
        guard isArchive(name) else { return nil }
        let lower = name.lowercased()
        if let suffix = tarSuffixes.sorted(by: { $0.count > $1.count }).first(where: lower.hasSuffix) {
            return single(file, base: String(name.dropLast(suffix.count)), format: .tar)
        }
        guard let member = ArchiveSet.identify(fileName: name) else {
            return single(file, base: String(name.dropLast(3)), format: .sevenZip)
        }

        let folder = file.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        var found: [Int: String] = [member.index: name]
        for other in names.sorted() {
            guard let candidate = ArchiveSet.identify(fileName: other), candidate.style == member.style,
                  candidate.base.lowercased() == member.base.lowercased(), found[candidate.index] == nil,
                  isFile(folder.appending(path: other)) else { continue }
            found[candidate.index] = other
        }

        let format: ArchiveFormat
        var base = member.base
        switch member.style {
        case .partNRar, .rNN: format = .rar
        case .zNN: format = .zip
        case .sevenZipNNN:
            format = .sevenZip
            base = String(base.dropLast(3))
        case .zipNNN:
            format = .zip
            base = String(base.dropLast(4))
        case .genericSplit: return nil
        }
        let isLoneArchive = found.count == 1
            && ((member.style == .rNN && member.index == 0) || member.index == ArchiveSet.lastIndex)
        if isLoneArchive { return single(file, base: base, format: format) }

        let url = { (name: String) in folder.appending(path: name, directoryHint: .notDirectory) }
        let numbered = found.filter { $0.key != ArchiveSet.lastIndex }
        let firstIndex = member.style.firstIndex
        var missing: Int?
        var expected = firstIndex
        for index in numbered.keys.sorted() {
            if index != expected { break }
            expected += 1
        }
        if expected <= (numbered.keys.max() ?? firstIndex - 1) || numbered[firstIndex] == nil {
            missing = expected - firstIndex + 1
        }
        var volumes = numbered.sorted { $0.key < $1.key }.map { url($0.value) }
        var first = url(numbered[firstIndex] ?? name)
        if member.style == .zNN {
            // The `.zip` closes the set and is the one that is opened.
            if let last = found[ArchiveSet.lastIndex] {
                first = url(last)
                volumes.append(first)
            } else {
                missing = missing ?? (numbered.count + 1)
            }
        }
        return ArchiveSource(first: first, volumes: volumes, base: base, format: format, style: member.style,
                             missingPart: missing)
    }

    private static func single(_ file: URL, base: String, format: ArchiveFormat) -> ArchiveSource {
        ArchiveSource(first: file, volumes: [file], base: base, format: format, style: nil, missingPart: nil)
    }

    private static func isFile(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path(percentEncoded: false), &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
}
