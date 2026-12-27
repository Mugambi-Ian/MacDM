import Foundation
import MacDMModels
import MacDMTestSupport
import MacDMTorrent
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import MacDM

private let hash = String(repeating: "c3", count: 20)

/// Counts the rows that a change would redraw.
final class Redraws: Sendable {
    private let number = Mutex(0)
    var count: Int { number.withLock { $0 } }
    func add() { number.withLock { $0 += 1 } }

    @MainActor static func watch(_ boxes: [RowBox]) -> Redraws {
        let redraws = Redraws()
        for box in boxes {
            withObservationTracking { _ = box.row } onChange: { redraws.add() }
        }
        return redraws
    }
}

/// The view models of the torrent inspector, fed with scripted snapshots.
@MainActor
struct InspectorTests {
    private func torrent(_ status: JobStatus = .running, name: String = "Album", isPrivate: Bool = false,
                         files: [TorrentFile] = [TorrentFile(path: ["d", "a"], length: 100),
                                                 TorrentFile(path: ["d", "b"], length: 300),
                                                 TorrentFile(path: ["c"], length: 600)],
                         pieceLength: Int64 = 100, pieceCount: Int = 10) -> Job {
        Job(kind: .torrent, name: name, sources: [Source(url: URL(filePath: "/nonexistent/x.torrent"))],
            destinationDirectory: "/nonexistent", finalPath: status == .completed ? "/nonexistent/\(name)" : nil,
            totalBytes: 1_000, status: status,
            torrent: TorrentState(infoHash: hash, pieceLength: pieceLength, pieceCount: pieceCount, isPrivate: isPrivate,
                                  files: files, trackers: [["http://t.example.com/secret/announce"],
                                                           ["udp://u.example.com:80/secret"]]))
    }

    private func peer(_ number: Int, down: Double = 0, client: String = "Client") -> PeerValue {
        PeerValue(address: "10.0.\(number / 256).\(number % 256):6881", client: client, progress: 0.5,
                  downloadBytesPerSecond: down, uploadBytesPerSecond: 0, flags: [.unchoked])
    }

    private func setUp(_ job: Job) -> (Fixture, InspectorModel) {
        let fixture = Fixture()
        fixture.show([job])
        fixture.model.selection = [job.id]
        let inspector = InspectorModel(app: fixture.model)
        inspector.show(job.id)
        return (fixture, inspector)
    }

    // MARK: Following the selection

    @Test func theWindowFollowsTheSelection() {
        let fixture = Fixture()
        let first = torrent(), second = torrent(name: "Other"), web = fixture.job("a.zip")
        fixture.show([first, second, web])
        let inspector = InspectorModel(app: fixture.model)
        #expect(inspector.target == .nothing)
        fixture.model.selection = [web.id]
        #expect(inspector.target == .other && inspector.job == nil)
        fixture.model.selection = [first.id, second.id]
        #expect(inspector.target == .several(2))
        fixture.model.selection = [first.id]
        #expect(inspector.target == .torrent(first.id) && inspector.job?.name == "Album")

        inspector.show(first.id)
        inspector.apply(TorrentProgress(jobID: first.id, phase: .downloading, peers: [peer(1)]))
        inspector.peerSelection = inspector.peers.ids
        // A snapshot of another torrent is not taken.
        inspector.apply(TorrentProgress(jobID: second.id, phase: .downloading))
        #expect(inspector.peers.rows.count == 1)
        inspector.show(second.id)
        #expect(inspector.peers.rows.isEmpty && inspector.peerSelection.isEmpty && inspector.numbers == nil)
    }

    @Test func getInfoOpensTheWindowForATorrentAndThePopoverOtherwise() {
        let fixture = Fixture()
        let job = torrent(), web = fixture.job("a.zip")
        fixture.show([job, web])
        var opened = 0
        fixture.model.openInspector = { opened += 1 }
        fixture.model.perform(.getInfo, on: [job.id])
        #expect(opened == 1 && fixture.model.selection == [job.id] && fixture.model.detailsID == nil)
        fixture.model.perform(.getInfo, on: [web.id])
        #expect(opened == 1 && fixture.model.detailsID == web.id)
    }

    // MARK: Peers

    @Test func T70_peerRowsSortAndKeepTheSelection() throws {
        let job = torrent()
        let (_, inspector) = setUp(job)
        func snapshot(_ peers: [PeerValue]) -> TorrentProgress {
            TorrentProgress(jobID: job.id, phase: .downloading, peersConnected: peers.count, peers: peers)
        }
        inspector.apply(snapshot([peer(2, down: 10), peer(1, down: 30), peer(3, down: 20)]))
        func addresses() -> [String] { inspector.peers.rows.map(\.value.address) }
        #expect(addresses() == [1, 2, 3].map { peer($0).address })

        inspector.peerSort = PeerSort(column: .download, ascending: false)
        #expect(addresses() == [1, 3, 2].map { peer($0).address })
        let chosen = try #require(inspector.peers.rows.last)
        inspector.peerSelection = [chosen.id]

        // New speeds move the row; it stays the same row and stays selected.
        inspector.apply(snapshot([peer(2, down: 90), peer(1, down: 30), peer(3, down: 20)]))
        #expect(inspector.peers.rows.first === chosen && inspector.peerSelection == [chosen.id])
        #expect(chosen.value.downloadBytesPerSecond == 90)

        // A peer that leaves takes its selection with it.
        inspector.apply(snapshot([peer(1, down: 30)]))
        #expect(inspector.peerSelection.isEmpty && inspector.peers.rows.count == 1)

        for column in PeerColumn.allCases {
            inspector.peerSort = PeerSort(column: column, ascending: true)
            #expect(!column.title.isEmpty && inspector.peers.rows.count == 1)
        }
        #expect(PeerSort(column: .download, ascending: false).announcement == "Sorted by Down, descending")
    }

    /// Two connections that show the same address are two rows.
    @Test func equalAddressesAreTwoRows() {
        let job = torrent()
        let (_, inspector) = setUp(job)
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, peers: [peer(1), peer(1, client: "B")]))
        #expect(inspector.peers.rows.count == 2 && Set(inspector.peers.rows.map(\.id)).count == 2)
    }

    @Test(arguments: [500, 5_000])
    func T70_anUpdateOfManyPeersWritesOnlyWhatChanged(count: Int) {
        let job = torrent()
        let (_, inspector) = setUp(job)
        var peers = (0..<count).map { peer($0, down: Double($0)) }
        func apply() -> RowChanges {
            inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, peers: peers)).peers
        }
        inspector.peerSort = PeerSort(column: .address, ascending: true)
        #expect(apply() == RowChanges(inserted: count, reordered: true))
        #expect(apply() == RowChanges())
        let rows = inspector.peers.rows

        peers[7].downloadedBytes = 5
        peers[9].progress = 0.75
        #expect(apply() == RowChanges(updated: 2))
        let kept = inspector.peers.rows.elementsEqual(rows, by: ===)
        #expect(kept)

        peers.remove(at: 3)
        peers.append(peer(count + 1))
        let changes = apply()
        #expect(changes.inserted == 1 && changes.removed == 1 && changes.updated == 0 && changes.operations == 3)
    }

    @Test func everyFlagHasALetterAndAMeaning() {
        let all = Set(PeerValue.Flag.allCases)
        #expect(Set(PeerFlags.order) == all && Set(all.map(PeerFlags.letter)).count == all.count)
        #expect(PeerFlags.letters([.seed, .incoming]) == "IF" && PeerFlags.spoken([]) == "No flags")
        #expect(PeerFlags.spoken([.seed]) == "Has every piece")
        var incoming = peer(1)
        incoming.flags = [.incoming]
        incoming.transport = .utp
        #expect(PeerColumn.connectionText(incoming) == "uTP, incoming")
    }

    // MARK: Trackers

    @Test func T70_trackerRows() {
        let job = torrent()
        let (fixture, inspector) = setUp(job)
        // Not active: the hosts of the job, and never more of an address than that.
        #expect(inspector.trackers.rows.map(\.value.host) == ["t.example.com", "u.example.com", "DHT", "Peer exchange", "Local discovery"])
        #expect(inspector.trackers.rows.allSatisfy { !"\($0.value)".contains("secret") })
        #expect(inspector.trackers.rows.first?.value.state == .inactive)

        let working = TorrentProgress.TrackerRow(host: "t.example.com", tier: 0, status: .working,
                                                 nextAnnounce: .seconds(1_800), lastAnnounce: .seconds(30),
                                                 peersReturned: 4, seeds: 2, leechers: 3)
        let failing = TorrentProgress.TrackerRow(host: "u.example.com", tier: 1, status: .failed("no answer"),
                                                 nextAnnounce: nil, peersReturned: 0)
        let snapshot = TorrentProgress(jobID: job.id, phase: .downloading, trackers: [working, failing],
                                       peersFromDHT: 5)
        inspector.apply(snapshot)
        let rows = inspector.trackers.rows.map(\.value)
        #expect(rows[0].tier == 1 && rows[0].status == "Working" && rows[0].seeds == 2 && rows[0].peers == 4)
        #expect(rows[0].lastAnnounce.hasSuffix("ago") && rows[0].nextAnnounce != Format.none)
        #expect(rows[1].status == "Failed" && rows[1].error == "no answer" && rows[2].peers == 5)
        inspector.trackerSelection = [inspector.trackers.rows[0].id]
        #expect(inspector.apply(snapshot).trackers == RowChanges())
        #expect(inspector.trackerSelection.count == 1)

        fixture.model.settings.torrentDHTEnabled = false
        inspector.apply(snapshot)
        #expect(inspector.trackers.rows.first { $0.value.kind == .dht }?.value.state == .off)

        // A private torrent has its trackers only.
        let closed = torrent(isPrivate: true)
        let (_, other) = setUp(closed)
        #expect(other.trackers.rows.allSatisfy { $0.value.kind == .tracker })
        #expect(other.canReannounce)
    }

    // MARK: Files

    @Test func T70_fileRowsProgressAndSelection() throws {
        let job = torrent()
        let (_, inspector) = setUp(job)
        let outline = inspector.files
        #expect(outline.roots.map(\.name) == ["d", "c"] && outline.selectedBytes == 1_000)
        #expect(outline.roots[0].progress == nil)

        func snapshot(_ received: [Int64]) -> TorrentProgress {
            TorrentProgress(jobID: job.id, phase: .downloading,
                            files: zip(received, [100, 300, 600] as [Int64]).map { .init(received: $0, length: $1) })
        }
        inspector.apply(snapshot([100, 100, 0]))
        let folder = outline.roots[0]
        let first = try #require(folder.children?.first)
        #expect(folder.progress == 500 && first.progress == 1_000 && first.isFinished && !folder.isFinished)
        // Only the rows that show something else are written: b and its folder.
        #expect(inspector.apply(snapshot([100, 250, 0])).files == 2)
        #expect(inspector.apply(snapshot([100, 250, 0])).files == 0)
        inspector.fileSelection = [first.id]
        inspector.apply(snapshot([100, 300, 1]))
        #expect(inspector.fileSelection == [first.id] && outline.roots[0] === folder)
        // Never complete before the last byte.
        inspector.apply(snapshot([100, 300, 599]))
        #expect(outline.roots[1].progress == 998)
    }

    @Test func fileChoicesReachTheQueue() async throws {
        let job = torrent()
        let (fixture, inspector) = setUp(job)
        await fixture.queue.insert([job])
        func stored() async -> [TorrentFile] { await fixture.queue.allJobs().first?.torrent?.files ?? [] }
        let folder = inspector.files.roots[0]

        inspector.setWanted(false, [folder.id])
        #expect(folder.mark == .none && inspector.files.selectedCount == 1)
        for _ in 0..<500 where await stored().filter(\.wanted).count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await stored().map(\.wanted) == [false, false, true])

        inspector.setPriority(1, [inspector.files.roots[1].id])
        for _ in 0..<500 where await stored().last?.priority != 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await stored().map(\.priority) == [0, 0, 1])

        // At least one file has to be left.
        inspector.setWanted(false, [inspector.files.roots[1].id])
        #expect(inspector.files.selectedCount == 1)

        inspector.toggleWanted([folder.id])
        #expect(folder.mark == .all)
        // A snapshot that comes before the queue has answered does not undo the choice.
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading))
        #expect(folder.mark == .all)
    }

    @Test func aCompletedTorrentCannotBeChangedAndItsFilesCanBeRevealed() async throws {
        let directory = try TemporaryDirectory()
        let root = directory.url.appending(path: "Album", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "d"), withIntermediateDirectories: true)
        var job = torrent(.completed, files: [TorrentFile(path: ["d", "a"], length: 100),
                                              TorrentFile(path: ["b"], length: 5, wanted: false)])
        job.finalPath = root.path(percentEncoded: false)
        let (fixture, inspector) = setUp(job)
        #expect(!inspector.canChooseFiles && inspector.files.roots[0].isFinished)
        inspector.setWanted(false, [inspector.files.roots[0].id])
        #expect(inspector.files.selectedCount == 1)
        let ids = Set(inspector.files.roots.map(\.id))
        #expect(inspector.canReveal(ids) && !inspector.canReveal([]))
        inspector.revealFiles(ids)
        // The unwanted file is not there.
        #expect(fixture.system.revealed.map(\.lastPathComponent) == ["d"])
        let inner = try #require(inspector.files.roots[0].children?.first)
        #expect(inspector.finishedFiles([inner.id]).map { $0.path(percentEncoded: false) }
            == [root.appending(path: "d/a").path(percentEncoded: false)])

        // Open: what is there is opened, and what is gone is said.
        inspector.openFiles([inner.id])
        #expect(fixture.system.opened.isEmpty && fixture.model.alertMessage?.contains("a") == true)
        try Data("x".utf8).write(to: root.appending(path: "d/a"))
        inspector.openFiles([inner.id])
        #expect(fixture.system.opened.map(\.lastPathComponent) == ["a"])
    }

    @Test func filesAreSearchedByNameAndFolder() {
        let (_, inspector) = setUp(torrent())
        #expect(inspector.shownFiles.count == inspector.files.roots.count)
        inspector.fileSelection = [inspector.files.roots[0].id]
        inspector.fileSearch = " D/A "
        #expect(inspector.shownFiles.map(\.name) == ["a"] && inspector.fileSelection.isEmpty)
        inspector.fileSearch = "nothing"
        #expect(inspector.shownFiles.isEmpty)
        inspector.show(nil)
        #expect(inspector.fileSearch.isEmpty)
    }

    @Test func theSpeedLogAveragesAndForgets() {
        var log = SpeedLog()
        let start = ContinuousClock.now
        for (second, speed) in [10.0, 20, .nan, 30].enumerated() { log.add(down: speed, up: 4, at: start + .seconds(second)) }
        #expect(log.points.count == 1 && log.points[0].down == 15 && log.points[0].up == 4)
        for second in stride(from: 5, through: 4_000, by: 1) { log.add(down: 1, up: 0, at: start + .seconds(second)) }
        #expect(log.points.count == 361 && log.points.last!.time - log.points[0].time <= SpeedLog.span)
    }

    @Test func speedsAreKeptWithTheInspectorClosed() {
        let job = torrent()
        let (fixture, inspector) = setUp(job)
        #expect(inspector.speeds == nil)
        fixture.model.handle(.progress(JobProgress(jobID: job.id, received: 1, total: 9, bytesPerSecond: 700)))
        fixture.model.handle(.summary(QueueSummary(running: 1)))
        fixture.model.handle(.activity(job.id, JobActivity(torrent: TorrentActivity(phase: .downloading, uploadBytesPerSecond: 50))))
        #expect(inspector.speeds?.points.map(\.down) == [700] && inspector.speeds?.points.map(\.up) == [50])
        draw(InspectorSpeedTab(inspector: inspector))
        fixture.model.handle(.jobRemoved(job.id))
        #expect(fixture.model.torrentSpeeds.isEmpty)
    }

    @Test func T70_aHundredThousandFiles() {
        let files = (0..<100_000).map { TorrentFile(path: ["f\($0 / 1_000)", "\($0)"], length: 10) }
        let job = torrent(files: files)
        let (_, inspector) = setUp(job)
        #expect(inspector.files.roots.count == 100 && inspector.files.selectedCount == 100_000)
        var received = [TorrentProgress.FileProgress](repeating: .init(received: 0, length: 10), count: files.count)
        func apply() -> Int {
            inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, files: received)).files
        }
        // Everything goes from unknown to 0: each row once.
        #expect(apply() == 100_100)
        #expect(apply() == 0)
        received[50_500].received = 10
        #expect(apply() == 2)
    }

    // MARK: Pieces

    private func runs(_ states: [(Int, SegmentState)], pieceLength: Int64 = 100) -> [SegmentSnapshot] {
        var start: Int64 = 0
        return states.compactMap { count, state in
            let end = start + Int64(count) * pieceLength
            defer { start = end }
            // `.backingOff` stands for a gap here: pieces that nobody wants.
            if state == .backingOff { return nil }
            return SegmentSnapshot(start: start, end: end, cursor: state == .complete ? end : start, state: state)
        }
    }

    @Test func T70_thePieceMapOfTenPieces() throws {
        let segments = runs([(3, .complete), (1, .active), (2, .unassigned), (4, .backingOff)])
        let map = try #require(PieceMap(segments: segments, pieceCount: 10, pieceLength: 100, cellLimit: 100))
        #expect(map.cells.count == 10 && map.piecesPerCell == 1 && !map.isApproximate)
        #expect(map.cells.map(\.state) == [.have, .have, .have, .downloading, .missing, .missing,
                                           .unwanted, .unwanted, .unwanted, .unwanted])
        #expect(map.have == 3 && map.downloading == 1 && map.missing == 2 && map.unwanted == 4)
        #expect(map.summary.contains("3 of 10 pieces downloaded") && map.summary.contains("4 not wanted"))
        #expect(PieceMap(segments: [], pieceCount: 10, pieceLength: 100, cellLimit: 10) == nil)
        #expect(PieceMap(segments: segments, pieceCount: 0, pieceLength: 0, cellLimit: 10) == nil)
    }

    @Test(arguments: [10, 20_000, 100_000])
    func T70_thePieceMapStaysBounded(count: Int) throws {
        let segments = runs([(count / 2, .complete), (count - count / 2, .unassigned)])
        let layout = PieceMapLayout(pieceCount: count, width: 700, height: 360)
        #expect(layout.cellLimit <= PieceMapLayout.maximumCells && layout.side >= 8 && layout.side <= 24)
        #expect(Double(layout.columns) * layout.side <= 700)
        let map = try #require(PieceMap(segments: segments, pieceCount: count, pieceLength: 100,
                                        cellLimit: layout.cellLimit))
        #expect(map.cells.count == min(count, layout.cellLimit))
        #expect(map.cells.first?.state == .have && map.cells.last?.state == .missing)
        #expect(map.have == count / 2 && map.have + map.missing == count)
    }

    /// The client joins neighbouring runs when there are more than it sends.
    @Test func joinedRunsAreShownAsPartAndSaid() throws {
        let joined = [SegmentSnapshot(start: 0, end: 1_000, cursor: 500, state: .unassigned)]
        let map = try #require(PieceMap(segments: joined, pieceCount: 10, pieceLength: 100, cellLimit: 5))
        #expect(map.isApproximate && map.cells.allSatisfy { $0.state == .partial && $0.fraction == 0.5 })
        #expect(map.have == 5 && map.missing == 5)
        // Numbers from nowhere do not reach past the end.
        let wild = [SegmentSnapshot(start: -5, end: .max, cursor: .max, state: .complete)]
        #expect(PieceMap(segments: wild, pieceCount: 4, pieceLength: 1, cellLimit: 9)?.have == 4)
    }

    @Test func thePieceMapFollowsTheJob() throws {
        let job = torrent(files: [TorrentFile(path: ["a"], length: 450),
                                  TorrentFile(path: ["b"], length: 550, wanted: false)])
        let (fixture, inspector) = setUp(job)
        #expect(inspector.pieceMap(cellLimit: 100) == nil)
        fixture.model.handle(.progress(JobProgress(jobID: job.id, received: 100, total: 450,
                                                   segments: runs([(1, .complete), (4, .unassigned)]))))
        fixture.model.handle(.summary(QueueSummary(running: 1)))
        #expect(inspector.pieceMap(cellLimit: 100)?.have == 1)

        var done = job
        done.status = .completed
        done.finalPath = "/nonexistent/x"
        fixture.model.handle(.jobChanged(done))
        let map = try #require(inspector.pieceMap(cellLimit: 100))
        #expect(map.have == 5 && map.unwanted == 5 && map.missing == 0)
    }

    // MARK: General

    @Test func theGeneralTabSaysWhatIsKnown() throws {
        let job = torrent()
        let (fixture, inspector) = setUp(job)
        func value(_ id: InfoLine.ID) -> String? {
            inspector.generalSections.flatMap(\.lines).first { $0.id == id }?.value
        }
        #expect(value(.infoHash) == hash && value(.privacy) == "Public" && value(.status) == "Downloading")
        #expect(value(.pieces)?.hasPrefix("10 pieces") == true && value(.encryption) == "Preferred")
        #expect(value(.peers) == nil && value(.portForwarding) == nil && value(.completed) == nil)
        var secret = peer(1)
        secret.isEncrypted = true
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, ratio: 0.5, peersConnected: 2,
                                        availability: 1.5, peers: [secret, peer(2)]))
        #expect(value(.encryption) == "Preferred, 1 of 2 peers encrypted")
        #expect(value(.availability) == Format.ratio(1.5))
        #expect(inspector.saveLocation == "/nonexistent")
        inspector.copyHash(.infoHash)
        #expect(fixture.system.copied == hash)
        inspector.peerSelection = inspector.peers.ids
        inspector.copyPeerAddresses(inspector.peerSelection)
        #expect(fixture.system.copied == "\(secret.address)\n\(peer(2).address)")
    }

    // MARK: The main list

    @Test func T70_aSecondOfFiveHundredTorrentsRedrawsOnlyWhatChanged() {
        let fixture = Fixture()
        let jobs = (0..<500).map { number in
            var job = torrent(.completed, name: "T\(number)")
            job.queueIndex = number
            return job
        }
        fixture.show(jobs)
        func activity(_ uploaded: Int64) -> JobActivity {
            JobActivity(torrent: TorrentActivity(phase: .seeding, uploadedBytes: uploaded))
        }
        for job in jobs { fixture.model.handle(.activity(job.id, activity(1))) }
        let shown = fixture.model.visible

        var redraws = Redraws.watch(shown)
        for job in jobs { fixture.model.handle(.activity(job.id, activity(1))) }
        #expect(redraws.count == 0)

        redraws = Redraws.watch(shown)
        for job in jobs.prefix(3) { fixture.model.handle(.activity(job.id, activity(2))) }
        #expect(redraws.count == 3)
        let same = fixture.model.visible.elementsEqual(shown, by: ===)
        #expect(same)
    }

    /// A progress report changes the row, and none of what the trackers and files tables read.
    @Test func T70_aProgressReportDoesNotRebuildTheTables() {
        let job = torrent()
        let (fixture, inspector) = setUp(job)
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, peers: [peer(1)]))
        let redraws = Redraws()
        withObservationTracking {
            _ = (inspector.canChooseFiles, inspector.canReannounce, inspector.canReveal([]))
            _ = (inspector.files.roots, inspector.trackers.rows, inspector.peers.rows)
        } onChange: { redraws.add() }
        fixture.model.handle(.progress(JobProgress(jobID: job.id, received: 100, total: 1_000)))
        fixture.model.handle(.summary(QueueSummary(running: 1)))
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, peers: [peer(1, down: 9)]))
        #expect(redraws.count == 0)
    }

    // MARK: Layout

    /// Every tab is built and laid out without a window.
    @Test func theInspectorViewsLayOut() {
        let job = torrent()
        let (fixture, inspector) = setUp(job)
        let snapshot = TorrentProgress(
            jobID: job.id, phase: .downloading, files: [100, 300, 600].map { .init(received: 1, length: $0) },
            trackers: [.init(host: "t.example.com", tier: 0, status: .working, nextAnnounce: .seconds(9), peersReturned: 1)],
            peers: (0..<500).map { peer($0) })
        inspector.apply(snapshot)
        fixture.model.handle(.progress(JobProgress(jobID: job.id, received: 100, total: 1_000,
                                                   segments: runs([(1, .complete), (9, .unassigned)]))))
        fixture.model.handle(.summary(QueueSummary(running: 1)))
        var tabs: [AnyView] = InspectorTab.allCases.map { tab in
            AnyView(InspectorContent(inspector: inspector, tab: .constant(tab)))
        }
        tabs.append(AnyView(PeerFlagLegend()))
        tabs.append(AnyView(InspectorWindow(model: Fixture().model)))
        for view in tabs {
            let host = NSHostingView(rootView: view.frame(width: 760, height: 520))
            host.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width > 100)
            _ = host.bitmapImageRepForCachingDisplay(in: host.bounds).map { host.cacheDisplay(in: host.bounds, to: $0) }
        }
        #expect(InspectorTab.speed.neighbour(1) == .general && InspectorTab.general.neighbour(-1) == .speed)
    }
}

/// The inspector on a torrent that runs inside this process, with a peer and a tracker on this Mac.
@MainActor
@Suite(.serialized)
struct InspectorLiveTests {
    @Test func T70_theInspectorShowsARunningTorrent() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.multiple("Inspected", [.init(["one.bin"], size: 700_000, seed: 4),
                                                           .init(["two.bin"], size: 900_000, seed: 5)],
                                              pieceLength: 32_768, trackers: [[tracker.httpURL]])
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let app = try LiveApp()
        // Slow enough to be looked at while it runs.
        await app.launchForTorrents {
            $0.limitEnabled = true
            $0.globalLimit = 60_000
        }
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual))
        app.model.selection = [id]
        let inspector = InspectorModel(app: app.model)

        for _ in 0..<600 where inspector.peers.rows.isEmpty || inspector.pieceMap(cellLimit: 100) == nil {
            await inspector.refresh()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(inspector.peers.rows.count == 1 && inspector.peers.rows.first?.value.flags.contains(.seed) == true)
        #expect(inspector.trackers.rows.first?.value.host == "127.0.0.1")
        #expect(inspector.files.files.count == 2 && inspector.files.roots.map(\.name) == ["one.bin", "two.bin"])
        #expect(inspector.pieceMap(cellLimit: 100)?.pieceCount == fixture.pieceCount)
        #expect(inspector.pieces?.pieceCount == fixture.pieceCount && inspector.pieceMap(cellLimit: 100)?.isApproximate == false)
        #expect(inspector.peers.rows.first?.value.source == .tracker)
        #expect(inspector.generalSections.flatMap(\.lines).contains { $0.id == .portForwarding })

        inspector.peerSelection = inspector.peers.ids
        await inspector.refresh()
        #expect(inspector.peerSelection == inspector.peers.ids && !inspector.peerSelection.isEmpty)

        let second = try #require(inspector.files.roots.last)
        inspector.setWanted(false, [second.id])
        await app.wait { app.job(id)?.torrent?.files.map(\.wanted) == [true, false] }
        inspector.jobDidChange()
        #expect(second.mark == .none && inspector.files.selectedCount == 1)

        app.model.perform(.pause, on: [id])
        await app.waitFor(.paused, id)
        await inspector.refresh()
        #expect(inspector.peers.rows.isEmpty && inspector.trackers.rows.first?.value.state == .inactive)
        await seeder.client.shutDown()
        await app.quit()
        #expect(app.blocked.isEmpty)
    }
}
