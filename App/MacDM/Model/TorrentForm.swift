import Foundation
import MacDMModels
import Observation

/// The torrent part of the Add sheet (spec/13 section 10.1).
@Observable @MainActor
final class TorrentForm {
    enum Status: Equatable {
        case idle
        /// Reading the file or fetching it from the web.
        case reading
        /// A magnet link of which only the name is known. Nobody has been asked.
        case nameOnly
        /// Peers are being asked for the files.
        case gettingInformation
        case ready
        case failed(String)
    }

    /// One look at a link. Changes when the owner allows more.
    struct Look: Equatable {
        var url: URL
        var mayAskPeers: Bool
    }

    private(set) var status = Status.idle
    /// The job that has this torrent already.
    private(set) var existing: Job.ID?
    let files = TorrentFiles()
    var seeding = SeedingChoice()
    /// Files that are there already are taken as they are.
    var skipsCheck = false

    private var url: URL?
    private var preview: TorrentPreview?
    /// A look is not repeated: a file that waited in the data directory is gone once it was read.
    @ObservationIgnored private var seen: [URL: TorrentPreview] = [:]

    func preview(of url: URL) -> TorrentPreview? { self.url == url ? preview : nil }

    var name: String? { preview?.name }
    var isPrivate: Bool { preview?.state.isPrivate ?? false }
    var totalBytes: Int64? { preview?.state.metadataComplete == true ? preview?.totalBytes : nil }

    /// A magnet link can be added before its files are known. What cannot be read cannot be added.
    var canAdd: Bool {
        switch status {
        case .ready: existing != nil || files.selectedCount > 0
        case .failed: preview != nil
        case .idle, .reading, .nameOnly, .gettingInformation: true
        }
    }

    /// For the draft: the torrent with the owner's choice of files and seeding.
    func state(of url: URL) -> TorrentState? {
        guard var state = preview(of: url)?.state else { return nil }
        if state.metadataComplete { state.files = files.files }
        state.seedPolicy = seeding.policy
        state.options.skipsCheck = skipsCheck
        return state
    }

    func reset() {
        status = .idle
        existing = nil
        url = nil
        preview = nil
        files.show([])
    }

    func run(_ look: Look, _ draft: JobDraft, queue: any QueueFacade, existing find: (TorrentState) -> Job.ID?) async {
        if url != look.url { reset() }
        url = look.url
        do {
            if preview == nil {
                status = .reading
                let found: TorrentPreview
                if let known = seen[look.url] { found = known } else { found = try await queue.inspectTorrent(draft) }
                seen[look.url] = found
                try Task.checkCancellation()
                take(found)
                existing = find(found.state)
            }
            guard let magnet = preview, existing == nil, !magnet.state.metadataComplete else {
                status = .ready
                return
            }
            guard look.mayAskPeers else {
                status = .nameOnly
                return
            }
            status = .gettingInformation
            let full = try await queue.fetchMetadata(magnet)
            seen[look.url] = full
            try Task.checkCancellation()
            take(full)
            // The metadata can show a second hash.
            existing = find(full.state)
            status = .ready
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            status = .failed((error as? EngineError)?.message() ?? error.localizedDescription)
        }
    }

    private func take(_ preview: TorrentPreview) {
        self.preview = preview
        files.show(preview.state.files)
    }

    /// The sheet closes: what was stored for torrents that were not added goes.
    func close(_ queue: any QueueFacade) {
        let hashes = Set(seen.values.map(\.state.infoHash))
        Task { for hash in hashes { await queue.forgetPreview(hash) } }
    }
}

/// A row of a file outline: a folder or a file.
struct TorrentNode: Identifiable, Equatable {
    /// The path inside the torrent.
    var id: String
    var name: String
    var length: Int64
    /// Positions in `TorrentState.files` of everything in it.
    var indices: [Int]
    /// nil for a file.
    var children: [TorrentNode]?
}

/// The files of a torrent with a check mark and a priority each.
@Observable @MainActor
final class TorrentFiles {
    enum Mark { case none, some, all }

    private(set) var files: [TorrentFile] = []
    private(set) var tree: [TorrentNode] = []
    private(set) var selectedCount = 0
    private(set) var selectedBytes: Int64 = 0

    init(_ files: [TorrentFile] = []) { show(files) }

    func show(_ new: [TorrentFile]) {
        let isSameTorrent = files.map(\.path) == new.map(\.path)
        files = new
        if !isSameTorrent { tree = Self.tree(new) }
        count()
    }

    func mark(_ node: TorrentNode) -> Mark {
        let wanted = node.indices.count { files.indices.contains($0) && files[$0].wanted }
        return wanted == 0 ? .none : wanted == node.indices.count ? .all : .some
    }

    /// nil: the files in the folder differ.
    func priority(_ node: TorrentNode) -> Int? {
        let values = Set(node.indices.filter(files.indices.contains).map { files[$0].priority })
        return values.count == 1 ? values.first : nil
    }

    func setWanted(_ wanted: Bool, _ node: TorrentNode) {
        change(node.indices) { $0.wanted = wanted }
    }

    func setPriority(_ priority: Int, _ node: TorrentNode) {
        change(node.indices) { $0.priority = priority }
    }

    func setAll(wanted: Bool) {
        change(Array(files.indices)) { $0.wanted = wanted }
    }

    private func change(_ indices: [Int], _ edit: (inout TorrentFile) -> Void) {
        var new = files
        for index in indices where new.indices.contains(index) { edit(&new[index]) }
        files = new
        count()
    }

    private func count() {
        var number = 0
        var bytes: Int64 = 0
        for file in files where file.wanted {
            number += 1
            let (sum, overflow) = bytes.addingReportingOverflow(max(0, file.length))
            bytes = overflow ? .max : sum
        }
        selectedCount = number
        selectedBytes = bytes
    }

    /// Folders first, each level by name.
    nonisolated static func tree(_ files: [TorrentFile]) -> [TorrentNode] {
        level(files, Array(files.indices), depth: 0, prefix: "")
    }

    /// Deeper folders are shown as one row.
    nonisolated private static let maximumDepth = 24

    nonisolated private static func level(_ files: [TorrentFile], _ indices: [Int], depth: Int, prefix: String) -> [TorrentNode] {
        var folders: [String: [Int]] = [:]
        var nodes: [TorrentNode] = []
        for index in indices {
            let path = files[index].path
            guard depth < path.count else { continue }
            if path.count == depth + 1 || depth >= maximumDepth {
                nodes.append(TorrentNode(id: "\(prefix)/\(index)", name: path[depth...].joined(separator: "/"),
                                         length: files[index].length, indices: [index]))
            } else {
                folders[path[depth], default: []].append(index)
            }
        }
        func inOrder(_ a: TorrentNode, _ b: TorrentNode) -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
        let groups = folders.map { name, inside in
            let id = "\(prefix)/\(name)/"
            return TorrentNode(
                id: id, name: name,
                length: inside.reduce(0) { sum, index in
                    let (total, overflow) = sum.addingReportingOverflow(max(0, files[index].length))
                    return overflow ? .max : total
                },
                indices: inside, children: level(files, inside, depth: depth + 1, prefix: id))
        }
        return groups.sorted(by: inOrder) + nodes.sorted(by: inOrder)
    }
}

/// A seeding policy as its controls hold it.
struct SeedingChoice: Equatable {
    enum Kind: CaseIterable { case standard, stop, ratio, minutes, forever }

    static let ratios = 0.1...100.0
    static let minutes = 1...527_040

    var kind = Kind.standard
    var ratio = 1.0
    var minutes = 60

    init(_ policy: SeedPolicy? = nil) {
        switch policy {
        case nil: break
        case .stopWhenComplete: kind = .stop
        case .untilRatio(let value):
            kind = .ratio
            ratio = value
        case .untilMinutes(let value):
            kind = .minutes
            minutes = value
        case .forever: kind = .forever
        }
    }

    /// For a menu; other values are set in the inspector.
    static let menu: [SeedPolicy?] = [nil, .stopWhenComplete, .untilRatio(1), .untilRatio(2), .untilMinutes(24 * 60), .forever]

    static func title(_ policy: SeedPolicy?) -> String {
        switch policy {
        case nil: String(localized: "Default")
        case .stopWhenComplete: String(localized: "Stop when complete")
        case .untilRatio(let ratio): String(localized: "Until the ratio is \(Format.ratio(ratio))")
        case .untilMinutes(let minutes): String(localized: "For \(Format.timeLeft(.seconds(minutes * 60)))")
        case .forever: String(localized: "Until I stop it")
        }
    }

    /// nil: the default from the settings.
    var policy: SeedPolicy? {
        switch kind {
        case .standard: nil
        case .stop: .stopWhenComplete
        case .ratio: .untilRatio(ratio.isFinite ? min(max(ratio, Self.ratios.lowerBound), Self.ratios.upperBound) : 1)
        case .minutes: .untilMinutes(min(max(minutes, Self.minutes.lowerBound), Self.minutes.upperBound))
        case .forever: .forever
        }
    }
}
