import CryptoKit
import Foundation
import MacDMModels
import Observation

/// How the main table shows the downloads: one after the other, or under the folders they are saved in.
enum ListStyle: String, CaseIterable, Sendable {
    case list, tree

    var title: String {
        switch self {
        case .list: String(localized: "List")
        case .tree: String(localized: "Tree")
        }
    }

}

/// A folder of the tree with what is saved in it.
struct FolderNode: Equatable, Sendable {
    /// The whole path.
    var path: String
    /// What the row says: the folder's name, more than one name where folders were joined, and at
    /// the top the path from the home folder.
    var title: String
    var folders: [FolderNode] = []
    /// In the order they were given.
    var jobs: [Job.ID] = []

    /// With those of the folders in it.
    var count: Int { folders.reduce(jobs.count) { $0 + $1.count } }
}

enum FolderTree {
    /// Where the download's file is, or will be.
    static func directory(of job: Job) -> String {
        if job.status == .completed, let path = job.finalPath, !path.isEmpty {
            return clean((path as NSString).deletingLastPathComponent)
        }
        return clean(job.destinationDirectory)
    }

    static func clean(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        return standard.isEmpty ? "/" : standard
    }

    /// The folders that hold the downloads. A folder that holds none itself and leads to one folder
    /// only is joined with that one, so the tree begins where the downloads are and has no rows
    /// that only lead further down.
    ///
    /// `made`: folders that the owner made here. They are rows of their own also while they are empty.
    static func build(_ items: [(id: Job.ID, directory: String)], made: [String] = [], home: String = NSHomeDirectory()) -> [FolderNode] {
        let root = Branch()
        func branch(at directory: String) -> Branch {
            var branch = root
            for name in clean(directory).split(separator: "/") {
                let name = String(name)
                if branch.children[name] == nil { branch.children[name] = Branch() }
                branch = branch.children[name] ?? branch
            }
            return branch
        }
        for item in items { branch(at: item.directory).jobs.append(item.id) }
        for path in made where path.hasPrefix("/") { branch(at: path).isMade = true }
        // What every download has in common is not shown as rows of its own.
        var top = root
        var path = ""
        while top.isPassage, let (name, only) = top.children.first {
            top = only
            path += "/" + name
        }
        func shown(_ path: String) -> String {
            let path = path.isEmpty ? "/" : path
            let home = clean(home)
            if path == home { return (path as NSString).lastPathComponent }
            return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        }
        if !top.jobs.isEmpty || top.isMade { return [node(top, path: path.isEmpty ? "/" : path, title: shown(path))] }
        return sorted(top.children).map { name, child in
            let joined = join(child, path: path + "/" + name)
            return node(joined.branch, path: joined.path, title: shown(joined.path))
        }
    }

    /// The same for a folder each time, and never that of a download.
    static func id(ofFolder path: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data(("folder:" + path).utf8)).prefix(16))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    private final class Branch {
        var children: [String: Branch] = [:]
        var jobs: [Job.ID] = []
        var isMade = false
        /// Holds nothing itself and only leads to one folder.
        var isPassage: Bool { jobs.isEmpty && !isMade && children.count == 1 }
    }

    private static func sorted(_ children: [String: Branch]) -> [(String, Branch)] {
        children.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }
    }

    private static func join(_ branch: Branch, path: String) -> (branch: Branch, path: String, names: [String]) {
        var branch = branch
        var path = path
        var names: [String] = []
        while branch.isPassage, let (name, only) = branch.children.first {
            branch = only
            path += "/" + name
            names.append(name)
        }
        return (branch, path, names)
    }

    private static func node(_ branch: Branch, path: String, title: String) -> FolderNode {
        FolderNode(path: path, title: title, folders: sorted(branch.children).map { name, child in
            let joined = join(child, path: (path == "/" ? "" : path) + "/" + name)
            return node(joined.branch, path: joined.path, title: ([name] + joined.names).joined(separator: "/"))
        }, jobs: branch.jobs)
    }
}

/// A folder's row in the table.
@Observable @MainActor
final class FolderBox: Identifiable {
    nonisolated let id: UUID
    let path: String
    let title: String
    let folders: [FolderBox]
    let jobs: [RowBox]
    /// With those of the folders in it.
    let all: [RowBox]

    init(_ node: FolderNode, boxes: [Job.ID: RowBox]) {
        id = FolderTree.id(ofFolder: node.path)
        path = node.path
        title = node.title
        folders = node.folders.map { FolderBox($0, boxes: boxes) }
        jobs = node.jobs.compactMap { boxes[$0] }
        all = folders.flatMap(\.all) + jobs
    }

    var withFolders: [FolderBox] { [self] + folders.flatMap(\.withFolders) }

    /// What is known of the sizes together.
    var totalBytes: Int64 { all.reduce(0) { $0 + ($1.row.total ?? 0) } }
    var bytesPerSecond: Double { all.reduce(0) { $0 + ($1.row.speed ?? 0) } }
    /// Until all that is in the folder is done.
    var timeLeft: Duration? { all.lazy.map(\.row).timeLeftTogether }

    var countText: String {
        if all.isEmpty { return String(localized: "No downloads") }
        return all.count == 1 ? String(localized: "1 download") : String(localized: "\(all.count.formatted()) downloads")
    }
}

/// A line of the main table: a download, or in the tree a folder.
enum ListEntry: Identifiable {
    case job(RowBox)
    case folder(FolderBox)

    nonisolated var id: UUID {
        switch self {
        case .job(let box): box.id
        case .folder(let folder): folder.id
        }
    }
}
