import Foundation
import MacDMModels
import MacDMTorrent
import Observation

/// What the inspector window shows. It follows the selection of the main window.
@Observable @MainActor
final class InspectorModel {
    enum Target: Equatable {
        case nothing
        case several(Int)
        /// A download that is not a torrent.
        case other
        case torrent(Job.ID)
    }

    /// The numbers of the last snapshot that the General tab shows. Without the rows, so that the
    /// tab is redrawn only when one of them changes.
    struct Numbers: Equatable, Sendable {
        var downloaded: Int64
        var uploaded: Int64
        var ratio: Double
        var availability: Double
        var uploadSpeed: Double
        var peersConnected: Int
        var seedsConnected: Int
        var peersKnown: Int
        var encryptedPeers: Int
    }

    /// What one snapshot changed.
    struct Update: Equatable {
        var peers = RowChanges()
        var trackers = RowChanges()
        var files = 0
        var operations: Int { peers.operations + trackers.operations + files }
    }

    @ObservationIgnored let app: AppModel
    let peers = LiveRows<PeerValue>()
    let trackers = LiveRows<TrackerValue>()
    let files = FileOutline()
    /// Pieces under way, those that have been so for longest first.
    let startedPieces = LiveRows<TorrentProgress.PieceMap.Started>()
    private(set) var numbers: Numbers?
    /// Exact. nil while the torrent is not active.
    private(set) var pieces: TorrentProgress.PieceMap?
    private(set) var webSeeds: [WebSeedValue] = []
    /// What the job allows, kept here so that a table is not rebuilt with every progress report.
    private(set) var canChooseFiles = false
    private(set) var canReannounce = false
    private(set) var canEditTrackers = false
    private(set) var isComplete = false
    private(set) var portForwarding: PortForwardingStatus?
    var peerSelection: Set<String> = []
    var trackerSelection: Set<String> = []
    /// Full addresses by row, only for those that the owner asked to see. They can hold passkeys: never
    /// logged, and forgotten when the tab or the torrent is left.
    var shownAddresses: [String: String] = [:]
    /// Why the tracker list was not changed. Never contains an address.
    var trackerProblem: String?
    /// Why a peer was not added.
    var peerProblem: String?
    var peerBan: PeerBan?
    @ObservationIgnored var isChangingTrackers = false { didSet { allow(job) } }
    @ObservationIgnored var trackerRowToSelect: String?
    @ObservationIgnored weak var undoManager: UndoManager?
    var fileSelection: Set<String> = []
    /// The row whose name is being changed, by its id.
    var renamedFile: String?
    var newFileName = ""
    var fileSearch = "" {
        // Nothing may be changed that is no longer on screen.
        didSet { if fileSearch != oldValue { fileSelection = [] } }
    }
    var peerSort = PeerSort(column: .address, ascending: true) {
        didSet {
            guard peerSort != oldValue else { return }
            sortPeers()
        }
    }
    @ObservationIgnored private(set) var shown: Job.ID?
    @ObservationIgnored private var snapshot: TorrentProgress?

    init(app: AppModel) {
        self.app = app
        sortPeers()
    }

    var target: Target {
        guard app.selection.count <= 1 else { return .several(app.selection.count) }
        guard let id = app.selection.first, let box = app.boxes[id] else { return .nothing }
        return box.row.job.kind == .torrent ? .torrent(id) : .other
    }

    var job: Job? {
        if case .torrent(let id) = target { return app.boxes[id]?.row.job }
        return nil
    }

    var row: JobRow? {
        if case .torrent(let id) = target { return app.boxes[id]?.row }
        return nil
    }

    var speeds: SpeedLog? { job.flatMap { app.torrentSpeeds[$0.id] } }

    /// Every file and folder, or the files whose name or folder holds what is searched for.
    var shownFiles: [FileNode] {
        let query = fileSearch.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? files.roots : files.matching(query)
    }

    private func sortPeers() {
        let sort = peerSort
        peers.areInOrder = { a, b in
            sort.column.compare(a, b) == (sort.ascending ? .orderedAscending : .orderedDescending)
        }
        peers.arrange()
    }

    // MARK: Updating

    /// Once a second while the window is open, and when the selection changes.
    func refresh() async {
        guard case .torrent(let id) = target else {
            show(nil)
            return
        }
        show(id)
        let snapshot = await app.queue.torrentSnapshot(id)
        let forwarding = await app.queue.portForwarding()
        // The selection may have moved on while the client was answering.
        guard !Task.isCancelled, shown == id, target == .torrent(id) else { return }
        if forwarding != portForwarding { portForwarding = forwarding }
        apply(snapshot)
        await refreshShownAddresses(id)
    }

    /// Leaves everything of the previous torrent behind.
    func show(_ id: Job.ID?) {
        guard id != shown else { return }
        shown = id
        snapshot = nil
        peers.clear()
        trackers.clear()
        files.show([], received: [], complete: false)
        allow(nil)
        peerSelection = []
        trackerSelection = []
        fileSelection = []
        renamedFile = nil
        fileSearch = ""
        hideAddresses()
        trackerProblem = nil
        peerProblem = nil
        peerBan = nil
        trackerRowToSelect = nil
        if numbers != nil { numbers = nil }
        apply(nil)
    }

    /// `new` is nil while the torrent is not active.
    @discardableResult
    func apply(_ new: TorrentProgress?) -> Update {
        guard let id = shown, let job = app.boxes[id]?.row.job, new == nil || new?.jobID == id else { return Update() }
        snapshot = new
        var update = Update()
        update.peers = peers.apply((new?.peers ?? []).map { ($0.address, $0) })
        update.trackers = trackers.apply(TrackerValue.rows(
            job: job, snapshot: new, settings: app.settings))
        update.files = showFiles(job)
        if update.peers.removed > 0 { peerSelection.formIntersection(peers.ids) }
        if update.trackers.removed > 0 {
            trackerSelection.formIntersection(trackers.ids)
            let left = shownAddresses.filter { trackers.ids.contains($0.key) }
            if left.count != shownAddresses.count { shownAddresses = left }
        }
        selectMovedTracker()
        let next = new.map {
            Numbers(downloaded: $0.downloadedBytes, uploaded: $0.uploadedBytes, ratio: $0.ratio,
                    availability: $0.availability, uploadSpeed: $0.uploadBytesPerSecond,
                    peersConnected: $0.peersConnected, seedsConnected: $0.seedsConnected, peersKnown: $0.peersKnown,
                    encryptedPeers: $0.peers.count(where: \.isEncrypted))
        }
        if next != numbers { numbers = next }
        if new?.pieces != pieces {
            pieces = new?.pieces
            maps = [:]
        }
        startedPieces.apply((new?.pieces?.started ?? []).map { ("\($0.piece)", $0) })
        let seeds = webSeedRows(job, new)
        if seeds != webSeeds { webSeeds = seeds }
        allow(job)
        return update
    }

    /// The job changed between snapshots.
    func jobDidChange() {
        guard let job = job, job.id == shown else { return }
        showFiles(job)
        allow(job)
        if snapshot == nil { apply(nil) }
    }

    /// What the job last said about its files, so that an edit on its way is not undone by it.
    @ObservationIgnored private var jobFiles: [TorrentFile] = []

    @discardableResult
    private func showFiles(_ job: Job) -> Int {
        let new = job.torrent?.files ?? []
        let list = new == jobFiles && !files.files.isEmpty ? files.files : new
        jobFiles = new
        return files.show(list, received: snapshot?.files ?? [], complete: job.status == .completed)
    }

    // MARK: Files

    private func allow(_ job: Job?) {
        let items = job.map { [ActionItem($0)] } ?? []
        let choose = JobAction.chooseFiles.isEnabled(for: items)
        let announce = JobAction.reannounce.isEnabled(for: items)
        let complete = job?.status == .completed && job?.finalPath != nil
        if choose != canChooseFiles { canChooseFiles = choose }
        let edit = job?.torrent?.isPrivate == false && !isChangingTrackers
        if announce != canReannounce { canReannounce = announce }
        if edit != canEditTrackers { canEditTrackers = edit }
        if complete != isComplete { isComplete = complete }
    }

    func setWanted(_ wanted: Bool, _ ids: Set<String>) {
        change(ids) { $0.wanted = wanted }
    }

    func setPriority(_ priority: Int, _ ids: Set<String>) {
        change(ids) { $0.priority = priority }
    }

    /// Space: everything chosen becomes unwanted, anything else becomes wanted.
    func toggleWanted(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        setWanted(!ids.allSatisfy { files.node($0)?.mark == .all }, ids)
    }

    private func change(_ ids: Set<String>, _ edit: (inout TorrentFile) -> Void) {
        guard canChooseFiles, let job = job, job.id == shown else { return }
        let new = files.changed(ids, edit)
        // At least one file has to be left.
        guard new != files.files, new.contains(where: \.wanted) else { return }
        files.show(new, received: snapshot?.files ?? [], complete: job.status == .completed)
        app.update(job.id, .torrentFiles(new))
    }

    /// One file; a folder's name is part of the names of its files.
    func canRename(_ ids: Set<String>) -> Bool {
        guard ids.count == 1, let node = ids.first.flatMap(files.node), let job else { return false }
        return node.children == nil && JobAction.rename.isEnabled(for: [ActionItem(job)])
    }

    func beginRenaming(_ ids: Set<String>) {
        guard canRename(ids), let node = ids.first.flatMap(files.node) else { return }
        newFileName = node.name
        renamedFile = node.id
    }

    func commitFileName() async {
        guard let renamed = renamedFile, let node = files.node(renamed), let file = node.indices.first, let id = shown else { return }
        let name = newFileName
        renamedFile = nil
        guard name != node.name else { return }
        await app.changeFiles(orSay: String(localized: "The file could not be renamed")) { try await $0.renameTorrentFile(id, file, to: name) }
    }

    /// Where the given rows are on the disk, for the finished ones.
    func finishedFiles(_ ids: Set<String>) -> [URL] {
        guard let job = job, job.status == .completed, let path = job.finalPath else { return [] }
        let root = URL(filePath: path)
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: root.path(percentEncoded: false), isDirectory: &isDirectory)
        return ids.compactMap(files.node).filter(\.isFinished).sorted { $0.id < $1.id }.compactMap { node in
            guard isDirectory.boolValue else { return root }
            guard let index = node.indices.first, files.files.indices.contains(index) else { return nil }
            var components = files.files[index].path
            if node.children != nil {
                // The folder: as many components of one of its files as the row is deep.
                let depth = node.id.split(separator: "/").count
                components = Array(components.prefix(depth))
            }
            return components.reduce(root) { $0.appending(path: $1) }
        }
    }

    /// Without looking at the disk, for the state of a button.
    func canReveal(_ ids: Set<String>) -> Bool {
        isComplete && ids.contains { files.node($0)?.isFinished == true }
    }

    func openFiles(_ ids: Set<String>) {
        app.open(finishedFiles(ids))
    }

    func revealFiles(_ ids: Set<String>) {
        let urls = finishedFiles(ids)
        if !urls.isEmpty { app.system.reveal(urls) }
    }

    // MARK: Commands

    func reannounce() {
        guard canReannounce, let job else { return }
        app.perform(.reannounce, on: [job.id])
    }

    func copyPeerAddresses(_ ids: Set<String>) {
        let addresses = peers.rows.filter { ids.contains($0.id) }.map(\.value.address)
        if !addresses.isEmpty { app.copy(addresses.joined(separator: "\n")) }
    }

    // MARK: Pieces

    // Kept so that a progress report, which changes none of this, does not count a large torrent again.
    @ObservationIgnored private var maps: [Int: PieceMap] = [:]
    @ObservationIgnored private var mapFiles: [TorrentFile] = []
    @ObservationIgnored private var wantedPieces: [Range<Int>]?

    /// nil when nobody has said which pieces are there.
    func pieceMap(cellLimit: Int) -> PieceMap? {
        guard let row, let torrent = row.job.torrent, torrent.metadataComplete else { return nil }
        if let pieces, shown == row.id {
            if torrent.files != mapFiles {
                mapFiles = torrent.files
                maps = [:]
                wantedPieces = PieceMap.wantedPieces(torrent, pieceCount: pieces.pieceCount)
            }
            if let map = maps[cellLimit] { return map }
            let map = PieceMap(pieces, wanted: wantedPieces, cellLimit: cellLimit)
            // One for the drawing and one for the text; more only while the window is resized.
            if maps.count >= 4 { maps = [:] }
            maps[cellLimit] = map
            return map
        }
        if row.job.status == .completed {
            return PieceMap(completed: torrent, cellLimit: cellLimit)
        }
        return PieceMap(segments: row.progress?.segments ?? [], pieceCount: torrent.pieceCount,
                        pieceLength: torrent.pieceLength, cellLimit: cellLimit)
    }
}
