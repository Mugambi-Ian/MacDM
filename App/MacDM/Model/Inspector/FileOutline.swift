import Foundation
import MacDMModels
import Observation

/// A folder or a file of the torrent. Its properties are written only when they change.
@Observable @MainActor
final class FileNode: Identifiable {
    nonisolated let id: String
    nonisolated let name: String
    nonisolated let length: Int64
    /// Positions in `TorrentState.files` of everything in it.
    nonisolated let indices: [Int]
    /// nil for a file.
    nonisolated let children: [FileNode]?

    fileprivate(set) var mark = TorrentFiles.Mark.all
    /// nil: the files in the folder differ.
    fileprivate(set) var priority: Int? = 0
    /// Thousandths of the wanted bytes that are verified; nil when unknown or nothing is wanted.
    fileprivate(set) var progress: Int?

    var isFinished: Bool { progress == 1_000 && mark != .none }

    fileprivate init(_ node: TorrentNode) {
        id = node.id
        name = node.name
        length = node.length
        indices = node.indices
        children = node.children.map { $0.map(FileNode.init) }
    }
}

/// The files of a torrent as the inspector shows them.
@Observable @MainActor
final class FileOutline {
    private(set) var roots: [FileNode] = []
    private(set) var files: [TorrentFile] = []
    private(set) var selectedCount = 0
    private(set) var selectedBytes: Int64 = 0
    @ObservationIgnored private var byID: [String: FileNode] = [:]
    @ObservationIgnored private var received: [TorrentProgress.FileProgress] = []
    /// The job is complete, so every wanted file is, and no client may be there to say so.
    @ObservationIgnored private var isComplete = false

    /// Returns the number of rows written.
    @discardableResult
    func show(_ new: [TorrentFile], received newReceived: [TorrentProgress.FileProgress], complete: Bool) -> Int {
        let isSame = files.elementsEqual(new) { $0.path == $1.path && $0.length == $1.length }
        if isSame, files == new, received == newReceived, isComplete == complete { return 0 }
        files = new
        received = newReceived
        isComplete = complete
        if !isSame {
            roots = TorrentFiles.tree(new).map(FileNode.init)
            byID = [:]
            var waiting = roots
            while let node = waiting.popLast() {
                byID[node.id] = node
                waiting += node.children ?? []
            }
        }
        var writes = 0
        for root in roots { _ = update(root, &writes) }
        var count = 0
        var bytes: Int64 = 0
        for file in new where file.wanted {
            count += 1
            bytes = Self.sum(bytes, file.length)
        }
        if count != selectedCount { selectedCount = count }
        if bytes != selectedBytes { selectedBytes = bytes }
        return writes
    }

    /// Files only, in the order of the torrent's folders.
    func matching(_ query: String) -> [FileNode] {
        var found: [FileNode] = []
        func look(_ nodes: [FileNode]) {
            for node in nodes {
                if let children = node.children {
                    look(children)
                } else if path(node).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    found.append(node)
                }
            }
        }
        look(roots)
        return found
    }

    /// With the folders it is in; a folder's own name.
    func path(_ node: FileNode) -> String {
        guard node.children == nil, let index = node.indices.first, files.indices.contains(index) else { return node.name }
        return files[index].path.joined(separator: "/")
    }

    func node(_ id: String) -> FileNode? { byID[id] }

    /// The files with `change` made to everything in the given rows.
    func changed(_ ids: Set<String>, _ change: (inout TorrentFile) -> Void) -> [TorrentFile] {
        var result = files
        var indices = Set<Int>()
        for id in ids { indices.formUnion(byID[id]?.indices ?? []) }
        for index in indices where result.indices.contains(index) { change(&result[index]) }
        return result
    }

    nonisolated fileprivate static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (total, overflow) = a.addingReportingOverflow(max(0, b))
        return overflow ? .max : total
    }

    /// One pass over the tree: each folder adds up what its children report.
    private struct Total {
        var files = 0
        var wanted = 0
        var wantedBytes: Int64 = 0
        var receivedBytes: Int64 = 0
        var priority: Int?
        var mixed = false

        mutating func add(_ other: Total) {
            files += other.files
            wanted += other.wanted
            wantedBytes = FileOutline.sum(wantedBytes, other.wantedBytes)
            receivedBytes = FileOutline.sum(receivedBytes, other.receivedBytes)
            if other.mixed || (priority != nil && other.priority != nil && priority != other.priority) { mixed = true }
            priority = priority ?? other.priority
        }
    }

    private func update(_ node: FileNode, _ writes: inout Int) -> Total {
        var total = Total()
        if let children = node.children {
            for child in children { total.add(update(child, &writes)) }
        } else if let index = node.indices.first, files.indices.contains(index) {
            let file = files[index]
            total = Total(files: 1, wanted: file.wanted ? 1 : 0, priority: file.priority)
            if file.wanted {
                total.wantedBytes = max(0, file.length)
                if received.count == files.count {
                    total.receivedBytes = min(max(0, received[index].received), total.wantedBytes)
                } else if isComplete {
                    total.receivedBytes = total.wantedBytes
                }
            }
        }
        let mark: TorrentFiles.Mark = total.wanted == 0 ? .none : total.wanted == total.files ? .all : .some
        let priority = total.mixed ? nil : total.priority
        var progress: Int?
        if total.wanted > 0, isComplete || received.count == files.count {
            // Never 1,000 before the last byte.
            progress = total.receivedBytes >= total.wantedBytes ? 1_000
                : min(999, Int(Double(total.receivedBytes) / Double(total.wantedBytes) * 1_000))
        }
        if node.mark != mark || node.priority != priority || node.progress != progress {
            node.mark = mark
            node.priority = priority
            node.progress = progress
            writes += 1
        }
        return total
    }
}
