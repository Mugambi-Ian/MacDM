import AppKit
import CryptoKit
import Foundation
import MacDMImport
import MacDMModels
import MacDMStore
import MacDMTorrent
import SwiftUI
@testable import MacDM

/// A queue that answers with made-up data and does nothing.
actor PictureQueue: QueueFacade {
    let torrent: TorrentState
    init(torrent: TorrentState) { self.torrent = torrent }

    func events() async -> AsyncStream<QueueEvent> { AsyncStream { $0.finish() } }
    func start() async throws {}
    func shutDown() async {}
    func allJobs() async -> [Job] { [] }
    func add(_ drafts: [JobDraft]) async -> [Job.ID] { [] }
    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] { [] }
    func insert(_ jobs: [Job]) async {}
    func resume(_ ids: [Job.ID]) async {}
    func pause(_ ids: [Job.ID]) async {}
    func startNow(_ ids: [Job.ID]) async {}
    func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async {}
    func restart(_ ids: [Job.ID]) async {}
    func move(_ ids: [Job.ID], before: Job.ID?) async {}
    func setPriority(_ ids: [Job.ID], _ p: Int) async {}
    func update(_ id: Job.ID, _ change: JobEdit) async {}
    func updateLink(_ id: Job.ID, newURL: URL, secrets: JobSecrets?) async throws {}
    func pauseAll() async {}
    func resumeAll() async {}
    func settingsDidChange() async {}

    func probe(_ request: JobRequest) async throws -> ProbeResult {
        let url = request.sources[0].url
        return ProbeResult(fileName: url.lastPathComponent, total: 1_288_490_188, isRanged: true, finalURL: url)
    }
    func inspectTorrent(_ draft: JobDraft) async throws -> TorrentPreview {
        var state = torrent
        if !draft.url.isFileURL { (state.files, state.metadataComplete) = ([], false) }
        return TorrentPreview(name: PictureSamples.torrentName, sourceURL: draft.url,
                              totalBytes: draft.url.isFileURL ? state.files.reduce(0) { $0 + $1.length } : nil, state: state)
    }
    func fetchMetadata(_ preview: TorrentPreview) async throws -> TorrentPreview {
        try await Task.sleep(for: .seconds(3_600))
        return preview
    }
    func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress? { await PictureSamples.snapshot(id, torrent.files) }
    func portForwarding() async -> PortForwardingStatus? { nil }
    func summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary {
        TorrentRecipeSummary(name: PictureSamples.torrentName, fileCount: 148, totalBytes: 5_368_709_120, pieceLength: 4_194_304, pieceCount: 1_280)
    }
    func createTorrent(_ recipe: TorrentRecipe, output: URL, startSeeding: Bool,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> Job.ID? {
        progress(0.42)
        try await Task.sleep(for: .seconds(3_600))
        return nil
    }
    func blocklistStatus() async -> BlocklistStatus {
        BlocklistStatus(rangeCount: 231_402, ignoredLines: 3, updatedAt: Date.now.addingTimeInterval(-86_400))
    }
    func bannedPeers() async -> [BannedPeer] {
        [BannedPeer(address: "203.0.113.24", bannedAt: Date.now.addingTimeInterval(-900)),
         BannedPeer(address: "2001:db8::7a1:4c", bannedAt: Date.now.addingTimeInterval(-7_200))]
    }
    func torrentStatistics() async -> TorrentStatistics? {
        var all = TorrentStatistics(since: Date.now.addingTimeInterval(-86_400 * 90))
        (all.session.downloadedBytes, all.session.uploadedBytes) = (3_400_000_000, 1_250_000_000)
        (all.session.activeSeconds, all.session.added, all.session.completed) = (5_400, 3, 2)
        (all.allTime.downloadedBytes, all.allTime.uploadedBytes) = (812_000_000_000, 1_040_000_000_000)
        (all.allTime.activeSeconds, all.allTime.added, all.allTime.completed) = (1_234_000, 214, 198)
        return all
    }
}

/// An import that stops in the middle.
final class PictureImporter: HyperDMImporting {
    let plan: ImportPlan
    let events: [ImportEvent]
    let ends: Bool
    init(_ plan: ImportPlan, events: [ImportEvent] = [], ends: Bool = true) { (self.plan, self.events, self.ends) = (plan, events, ends) }

    func isAvailable() async -> Bool { true }
    func makePlan() async throws -> ImportPlan { plan }
    func commit(_ plan: ImportPlan, options: ImportOptions) async -> AsyncStream<ImportEvent> {
        AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            if ends { continuation.finish() }
        }
    }
    func lastReport() async -> ImportReport? { nil }
    func isRepeatImport() async -> Bool { false }
}

@MainActor
enum PictureSamples {
    nonisolated static let torrentName = "Public Domain Film Archive 2026"
    static let folder = "/Users/sample/Downloads"
    static let hash = "9f2c41d07be35a86c1f0d94e7723ab58604dc19e"

    static var torrentState: TorrentState {
        let mega: Int64 = 1_048_576
        return TorrentState(
            infoHash: hash, pieceLength: 4 * mega, pieceCount: 1_280,
            files: [TorrentFile(path: ["Films", "The Long Harbour (1921).mkv"], length: 2_100 * mega, priority: 1),
                    TorrentFile(path: ["Films", "Winter Lights (1924).mkv"], length: 1_700 * mega),
                    TorrentFile(path: ["Films", "Notes on Restoration, Second Edition with Corrections.pdf"], length: 38 * mega, priority: -1),
                    TorrentFile(path: ["Extras", "Posters.zip"], length: 760 * mega, wanted: false),
                    TorrentFile(path: ["Extras", "Interview.mp4"], length: 512 * mega),
                    TorrentFile(path: ["Read Me.txt"], length: 4_096)],
            trackers: [["https://tracker.example.com/announce", "udp://backup.example.com:6969/announce"],
                       ["https://open.example.org/announce"], ["udp://slow.example.net:1337/announce"],
                       ["http://192.168.1.20:8080/announce"]],
            webSeeds: ["https://mirror.example.com/films/"], uploadedBytes: 911_000_000, downloadedBytes: 3_100_000_000,
            comment: "Scans of films whose copyright has ended.", creator: "Sample Maker 2.1",
            creationDate: Date.now.addingTimeInterval(-86_400 * 12))
    }

    static func job(_ name: String, _ status: JobStatus, _ index: Int, total: Int64?, received: Int64 = 0, hours: Double = 1,
                    category: Category? = nil, error: EngineError? = nil, extraction: ExtractionResult? = nil) -> Job {
        Job(name: name, sources: [Source(url: URL(string: "https://files.example.com/pub/" + name.replacing(" ", with: "%20"))!)],
            destinationDirectory: folder, finalPath: status == .completed ? "\(folder)/\(name)" : nil, totalBytes: total,
            receivedBytes: status == .completed ? total ?? 0 : received, status: status, category: category, queueIndex: index,
            createdAt: Date.now.addingTimeInterval(-3_600 * hours), startedAt: Date.now.addingTimeInterval(-3_500 * hours),
            completedAt: status == .completed ? Date.now.addingTimeInterval(-1_800 * hours) : nil,
            lastError: error?.jobError(), extraction: extraction)
    }

    static func torrent(_ status: JobStatus, _ index: Int, name: String = torrentName, hours: Double = 5) -> Job {
        var state = torrentState
        if status == .completed { state.seeding = .active(since: Date.now.addingTimeInterval(-7_000)) }
        let total = state.files.filter(\.wanted).reduce(0) { $0 + $1.length }
        return Job(kind: .torrent, name: name, sources: [Source(url: URL(filePath: "/nonexistent/sample.torrent"))],
                   destinationDirectory: folder, finalPath: status == .completed ? "\(folder)/\(name)" : nil, totalBytes: total,
                   receivedBytes: status == .completed ? total : total * 6 / 10, status: status, category: .video, queueIndex: index,
                   torrent: state, createdAt: Date.now.addingTimeInterval(-3_600 * hours),
                   completedAt: status == .completed ? Date.now.addingTimeInterval(-9_000) : nil)
    }

    static func progress(_ job: Job, _ fraction: Double, speed: Double, resumable: Bool = true) -> JobProgress {
        let total = job.totalBytes ?? 0
        let part = total / 4
        let shares = [1.0, fraction, fraction * 0.8, fraction * 0.6]
        let states: [SegmentState] = [.complete, .active, .active, .backingOff]
        let segments = (0..<4).map { index -> SegmentSnapshot in
            let start = part * Int64(index)
            let done = Int64(Double(part) * shares[index])
            return SegmentSnapshot(start: start, end: start + part, cursor: start + done, state: states[index])
        }
        let received = Int64(Double(total) * fraction)
        return JobProgress(jobID: job.id, received: received, total: job.totalBytes, bytesPerSecond: speed,
                           eta: .seconds(Double(total - received) / speed), connectionsActive: 7, connectionsTarget: 8,
                           resumable: resumable, segments: job.kind == .torrent ? [] : segments,
                           sources: [SourceStatus(index: 0, host: "files.example.com", state: .ok, bytes: received, bytesPerSecond: speed, connections: 7)])
    }

    static func activity(_ phase: TorrentProgress.Phase, up: Double = 0, ratio: Double = 0.29) -> JobActivity {
        JobActivity(torrent: TorrentActivity(phase: phase, uploadBytesPerSecond: up, uploadedBytes: 911_000_000, ratio: ratio,
                                             peersConnected: 24, seedsConnected: 9, peersKnown: 131, availability: 9.4))
    }

    /// Every kind of row.
    static func fill(_ model: AppModel) {
        let image = job("Workshop Image 14.2.iso", .running, 1, total: 4_812_000_000, received: 2_900_000_000, hours: 0.4, category: .apps)
        let film = torrent(.running, 2, hours: 2)
        let seed = torrent(.completed, 9, name: "Open Course Library", hours: 60)
        let moved = torrent(.completed, 10, name: "Field Recordings", hours: 80)
        let jobs = [
            image, film,
            job("Lecture 07 – Tides and Harbours.mp4", .queued, 3, total: 734_000_000, hours: 0.3, category: .video),
            job("Survey Data.csv", .waiting, 4, total: 88_000_000, hours: 0.2, category: .documents),
            job("Map Tiles North.zip", .paused, 5, total: 1_610_000_000, received: 512_000_000, hours: 9, category: .archives),
            job("Old Catalogue.pdf", .failed, 6, total: 42_000_000, received: 8_000_000, hours: 26, category: .documents,
                error: .linkExpired(host: "files.example.com")),
            job("Annual Report.pdf", .completed, 7, total: 2_400_000, hours: 27, category: .documents),
            job("Typefaces.zip", .completed, 8, total: 61_000_000, hours: 30, category: .archives,
                extraction: ExtractionResult(folder: "\(folder)/Typefaces")),
            job("Photo Set.rar", .completed, 11, total: 940_000_000, hours: 50, category: .archives,
                extraction: ExtractionResult(problem: "The archive is damaged or incomplete.")),
            seed, moved,
        ]
        for job in jobs { model.handle(.jobChanged(job)) }
        model.handle(.progress(progress(image, 0.61, speed: 24_600_000)))
        model.handle(.progress(progress(film, 0.6, speed: 6_300_000)))
        model.handle(.activity(film.id, activity(.downloading, up: 410_000)))
        model.handle(.activity(jobs[3].id, JobActivity(waitReason: .network)))
        model.handle(.activity(seed.id, activity(.seeding, up: 1_250_000, ratio: 1.84)))
        model.handle(.activity(moved.id, activity(.moving(0.35))))
        model.handle(.summary(QueueSummary(running: 2, queued: 1, waiting: 1, totalBytesPerSecond: 30_900_000, aggregateFraction: 0.6,
                                           seeding: 1, uploadBytesPerSecond: 1_660_000)))
        model.rebuild()
        model.flushPending()
    }

    static func snapshot(_ job: Job) -> TorrentProgress { snapshot(job.id, job.torrent?.files ?? []) }

    static func snapshot(_ id: Job.ID, _ all: [TorrentFile]) -> TorrentProgress {
        let files = all.enumerated().map { index, file in
            TorrentProgress.FileProgress(received: file.wanted ? Int64(Double(file.length) * [0.72, 0.55, 1, 0, 0.3, 1][index]) : 0, length: file.length)
        }
        var bits = Data(count: 160)
        for piece in 0..<1_280 where piece < 420 || piece % 3 == 0 && piece < 1_000 { bits[piece / 8] |= 0x80 >> UInt8(piece % 8) }
        let clients = ["Transmission 4.0.6", "qBittorrent 5.1.0", "MacDM 1.0", "Deluge 2.1.1", "libtorrent 2.0.11", "µTorrent 3.6"]
        let sources: [TorrentProgress.PeerRow.Source?] = [.tracker, .dht, nil, .incoming]
        let flags: [Set<TorrentProgress.PeerRow.Flag>] = [[.interested, .unchoked, .seed], [.incoming, .unchoked], [.choking, .snubbed], [.incoming, .unchoked]]
        let peers = (0..<24).map { index -> TorrentProgress.PeerRow in
            let kind = index % 4
            let address = index % 5 == 4 ? "[2001:db8::\(index)a:4c1]:51413" : "198.51.100.\(index * 9 + 4):\(6_881 + index)"
            let down: Double = kind == 0 ? Double(24 - index) * 61_000 : 0
            let up: Double = kind == 1 ? 52_000 : 0
            return TorrentProgress.PeerRow(
                address: address, transport: index % 3 == 0 ? .utp : .tcp, client: clients[index % 6],
                progress: kind == 0 ? 1 : Double(index) / 24, downloadBytesPerSecond: down, uploadBytesPerSecond: up,
                downloadedBytes: Int64(24 - index) * 11_000_000, uploadedBytes: Int64(index) * 1_900_000,
                flags: flags[kind], isEncrypted: index % 2 == 0, source: sources[kind])
        }
        return TorrentProgress(
            jobID: id, phase: .downloading, downloadedBytes: 3_100_000_000, uploadedBytes: 911_000_000, ratio: 0.29,
            downloadBytesPerSecond: 6_300_000, uploadBytesPerSecond: 410_000, peersConnected: 24, seedsConnected: 6, peersKnown: 131,
            availability: 9.4, files: files,
            trackers: [
                .init(host: "tracker.example.com", tier: 0, status: .working, nextAnnounce: .seconds(1_260), lastAnnounce: .seconds(540),
                      peersReturned: 50, seeds: 41, leechers: 12, completed: 1_840),
                .init(host: "backup.example.com:6969", tier: 0, status: .notContacted, nextAnnounce: nil, peersReturned: 0),
                .init(host: "open.example.org", tier: 1, status: .failed("The tracker refused: this torrent is not registered here"),
                      nextAnnounce: .seconds(1_700), lastAnnounce: .seconds(100), peersReturned: 0),
                .init(host: "slow.example.net:1337", tier: 2, status: .announcing, nextAnnounce: nil, peersReturned: 0),
                .init(host: "192.168.1.20:8080", tier: 3, status: .failed(TrackerValue.refusal), nextAnnounce: nil, peersReturned: 0),
            ],
            peersFromDHT: 38, peersFromExchange: 17, peers: peers, peersFromLocalDiscovery: 1,
            pieces: TorrentProgress.PieceMap(
                pieceCount: 1_280, verified: bits,
                started: [421, 422, 424, 700, 1_010].enumerated().map { .init(piece: $1, received: 700_000 * ($0 + 1), size: 4_194_304) },
                availability: (0..<1_280).map { $0 > 1_180 && $0 < 1_200 ? 0 : 3 + ($0 * 7 / 40) % 9 }),
            webSeeds: [.init(host: "mirror.example.com", status: .downloading, connections: 2, bytesPerSecond: 1_900_000, downloadedBytes: 402_000_000)])
    }

    static var plan: ImportPlan {
        let file = URL(filePath: "/nonexistent/sample.part")
        let meta = HyperDMMeta(url: "https://files.example.com/a", total: 1_610_000_000, etag: "\"a\"", lastModified: nil, dest: "/nonexistent/a", segments: [])
        func adopt(_ copies: Bool) -> PlannedAction {
            .adopt(AdoptionCandidate(partFile: file, metaFile: file, meta: meta, recordedBytes: 512_000_000, needsFullCopy: copies))
        }
        return ImportPlan(hyperDMWasRunning: false, jobs: [
            PlannedJob(job: job("Map Tiles North.zip", .paused, 1, total: 1_610_000_000), action: adopt(false)),
            PlannedJob(job: job("Lecture 08 – A Long Title About Rivers and Their Banks.mp4", .paused, 2, total: 1_900_000_000), action: adopt(true)),
            PlannedJob(job: job("Survey Data.csv", .paused, 3, total: 88_000_000), action: .importFresh(reason: "No partial file")),
            PlannedJob(job: job("Annual Report.pdf", .completed, 4, total: 2_400_000), action: .importFresh(reason: "Finished")),
            PlannedJob(job: job("Typefaces.zip", .completed, 5, total: 61_000_000), action: .skip(reason: "Already in MacDM")),
        ], settings: Settings(), settingsImported: ["download_dir", "max_running"])
    }

    static func report(_ plan: ImportPlan) -> ImportReport {
        ImportReport(date: .now, hyperdmVersion: "2.4", hyperdmWasRunning: false, settingsImported: 14, settingsSkipped: ["theme"],
                     jobs: plan.jobs.enumerated().map { index, item in
                         .init(id: item.id, name: item.job.name, result: index < 1 ? .adopted : index == 4 ? .skipped : .imported,
                               reason: index == 4 ? "Already in MacDM" : index == 2 ? "No partial file" : nil, adoptedBytes: index < 1 ? 512_000_000 : nil,
                               rewoundBytes: index < 1 ? 1_048_576 : nil)
                     }, unmappedKeys: ["sidebar_width"])
    }
}

/// The app's model with made-up data and nothing behind it.
@MainActor
struct PictureStage {
    let model: AppModel
    let queue = PictureQueue(torrent: PictureSamples.torrentState)
    let pasteboard = SpyPasteboard()
    let time = ManualDesktopClock()
    let clock = ManualNow()

    init(_ configure: (inout Settings) -> Void = { _ in }) {
        var settings = Settings()
        settings.downloadDirectory = PictureSamples.folder
        configure(&settings)
        let clock = clock
        model = AppModel(services: AppServices(queue: queue, settings: SampleSettingsStore(settings), initialSettings: settings),
                         defaults: nil, system: FakeSystem(), now: { clock.instant })
        model.installDesktop(DesktopDependencies(pasteboard: pasteboard, notifications: FakeCentre(), dockTile: FakeDockTile(),
                                                 loginItem: FakeLoginItem(), clock: time.clock))
    }

    static func full() -> PictureStage {
        let stage = PictureStage()
        PictureSamples.fill(stage.model)
        return stage
    }

    func job(_ name: String) -> Job { model.boxes.values.first { $0.row.job.name == name }!.row.job }

    func inspector() -> InspectorModel {
        let job = job(PictureSamples.torrentName)
        model.selection = [job.id]
        let inspector = InspectorModel(app: model)
        inspector.show(job.id)
        inspector.apply(PictureSamples.snapshot(job))
        return inspector
    }
}
