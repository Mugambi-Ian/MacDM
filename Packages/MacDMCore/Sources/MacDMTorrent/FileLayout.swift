import Foundation
import MacDMModels

/// Maps the files of a torrent to places on disk. The only place where payload paths are made, so
/// that renaming and moving have one thing to change.
struct FileLayout: Sendable, Equatable {
    static let padDirectory = ".macdm-pad"

    enum Location: Sendable, Equatable {
        /// At its path in the torrent.
        case payload
        /// `.macdm-pad/<index>`: bytes of an unwanted file that share a piece with a wanted one.
        case pad
        /// Padding: zeros that are never stored.
        case virtual
    }

    /// The folder the owner chose. Opened as given; everything below it is opened without
    /// following symbolic links.
    var directory: String
    /// `<name>.macdmpart`, or the final name once complete.
    var root: String
    let isSingleFile: Bool
    /// Path below the root, one entry per file of the metainfo.
    var paths: [[String]]
    var locations: [Location]
    /// Unfinished files whose names end in `.part` until they are complete.
    var suffixed: Set<Int> = []
    /// Where files were before a rename that may not have been carried out.
    var former: [Int: [String]] = [:]

    static let suffix = ".part"

    /// With the names in `files`, which are those of `TorrentState.files`.
    init(directory: String, root: String, metainfo: Metainfo, files: [TorrentFile]) {
        self.init(directory: directory, root: root, metainfo: metainfo, wanted: TorrentContent.wanted(metainfo, files))
        guard !isSingleFile else { return }
        for (index, file) in zip(metainfo.visibleFiles, files) { paths[index] = file.path }
    }

    /// `path`: the file or folder itself.
    init(path: String, metainfo: Metainfo, files: [TorrentFile]) {
        let url = URL(filePath: path, directoryHint: .notDirectory)
        var directory = url.deletingLastPathComponent().path(percentEncoded: false)
        if directory.count > 1, directory.hasSuffix("/") { directory.removeLast() }
        self.init(directory: directory, root: url.lastPathComponent, metainfo: metainfo, files: files)
    }

    init(directory: String, root: String, metainfo: Metainfo, wanted: [Bool]) {
        self.directory = directory
        self.root = root
        isSingleFile = metainfo.isSingleFile
        paths = metainfo.files.map(\.path)
        locations = zip(metainfo.files, wanted).map { file, wanted in
            file.isPadding ? .virtual : wanted || metainfo.isSingleFile ? .payload : .pad
        }
    }

    var rootPath: String { directory.hasSuffix("/") ? directory + root : directory + "/" + root }

    /// Path components below `directory`. nil for padding.
    func components(_ file: Int) -> [String]? {
        switch locations[file] {
        case .payload: isSingleFile ? [root] : suffixed.contains(file) ? Self.suffixed([root] + paths[file]) : [root] + paths[file]
        case .pad: [root, Self.padDirectory, String(file)]
        case .virtual: nil
        }
    }

    static func suffixed(_ path: [String]) -> [String] { Array(path.dropLast()) + [(path.last ?? "") + suffix] }

    /// Everywhere the file could be: under its name, with the suffix, among the pads, or under the name
    /// it had before.
    func places(_ file: Int) -> [[String]] {
        guard locations[file] != .virtual, !isSingleFile else { return components(file).map { [$0] } ?? [] }
        let names = [paths[file]] + (former[file].map { [$0] } ?? [])
        return names.flatMap { [[root] + $0, Self.suffixed([root] + $0)] } + [[root, Self.padDirectory, String(file)]]
    }

    /// For files that nobody has open: those that have the suffix on disk have it here.
    var asFound: FileLayout {
        var layout = self
        func exists(_ path: [String]) -> Bool {
            var information = stat()
            return lstat((directory as NSString).appendingPathComponent(path.joined(separator: "/")), &information) == 0
        }
        for index in suffixable where locations[index] == .payload {
            let path = [root] + paths[index]
            if !exists(path), exists(Self.suffixed(path)) { layout.suffixed.insert(index) }
        }
        return layout
    }

    /// Files that may carry the suffix: another file of the torrent must not have that very name.
    var suffixable: Set<Int> {
        guard !isSingleFile else { return [] }
        let taken = Set(paths.map { Self.key($0) })
        return Set(paths.indices.filter { locations[$0] != .virtual && !taken.contains(Self.key(Self.suffixed(paths[$0]))) && (paths[$0].last?.utf8.count ?? 0) + Self.suffix.utf8.count <= 255 })
    }

    /// Two paths with the same key are the same file on a volume that ignores case.
    static func key(_ path: [String]) -> String { path.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased() }

    /// Whether `path` could be the new place of a file: it is not the name of another file or of a folder
    /// of the torrent, and no part of it is a file.
    func isFree(_ path: [String], for file: Int) -> Bool {
        let new = Self.key(path)
        for (index, other) in paths.enumerated() where index != file && locations[index] != .virtual {
            let key = Self.key(other)
            if key == new || key.hasPrefix(new + "/") || new.hasPrefix(key + "/") { return false }
        }
        return Self.key(Array(path.prefix(1))) != Self.key([Self.padDirectory])
    }
}
