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
        case .payload: isSingleFile ? [root] : [root] + paths[file]
        case .pad: [root, Self.padDirectory, String(file)]
        case .virtual: nil
        }
    }
}
