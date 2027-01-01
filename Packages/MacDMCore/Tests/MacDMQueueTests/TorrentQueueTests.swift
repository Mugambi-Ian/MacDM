import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

@testable import MacDMQueue

extension AddOutcome {
    var isRejected: Bool { if case .rejected = self { true } else { false } }
}

/// A torrent client that does only what the test tells it to.
final class FakeTorrents: TorrentDownloading {
    struct State {
        var started: [Job] = []
        var paused: [Job.ID] = []
        var cancelled: [(id: Job.ID, deleteFiles: Bool)] = []
        var selections: [[TorrentFile]] = []
        var seeding: [Bool] = []
        var limits: [(global: Int64?, perJob: [Job.ID: Int64])] = []
        var streams: [Job.ID: AsyncStream<JobEvent>.Continuation] = [:]
        var snapshots: [Job.ID: TorrentProgress] = [:]
        var previews: [String: TorrentPreview] = [:]
        var networkChanges = 0
        var checkpoints = 0
        var settingsChanges = 0
        var rechecked: [Job.ID] = []
        var isShutDown = false
        var options: [(Job.ID, TorrentOptions)] = []
        var cancelledChecks: [Job.ID] = []
        /// What `pause` waits for.
        var pausing: Task<Void, Never>?
        var created: CreatedTorrent?
        /// What `settleMoves` finds.
        var places: [Job.ID: String] = [:]
        /// Folders that the queue said were renamed, with the torrent in them.
        var renamedFolders: [(id: Job.ID, old: String, new: String)] = []
        /// What a call that works on files does. nil: it is not possible.
        var fileWork: (@Sendable (String, Job, @Sendable (Double) -> Void) async throws -> TorrentState)?
    }
    let state = Mutex(State())

    var active: Set<Job.ID> { state.withLock { Set($0.streams.keys) } }
    func starts(_ id: Job.ID) -> Int { state.withLock { $0.started.count { $0.id == id } } }

    func inspect(_ input: TorrentInput) async throws -> TorrentPreview {
        let key = switch input {
        case .file(let data): String(decoding: data, as: UTF8.self)
        case .magnet(let text): text
        }
        guard let preview = state.withLock({ $0.previews[key] }) else { throw EngineError.invalidTorrent("not scripted") }
        return preview
    }

    func start(_ job: Job, resume: Bool) -> AsyncStream<JobEvent> {
        let (stream, continuation) = AsyncStream<JobEvent>.makeStream()
        state.withLock {
            $0.started.append(job)
            $0.streams[job.id] = continuation
        }
        return stream
    }

    func pause(_ id: Job.ID) async {
        await state.withLock { $0.pausing }?.value
        state.withLock {
            $0.paused.append(id)
            $0.streams.removeValue(forKey: id)?.finish()
        }
    }

    func cancel(_ id: Job.ID, deleteFiles: Bool) async {
        state.withLock {
            $0.cancelled.append((id, deleteFiles))
            $0.streams.removeValue(forKey: id)?.finish()
        }
    }

    func setFileSelection(_ id: Job.ID, _ files: [TorrentFile]) async { state.withLock { $0.selections.append(files) } }
    func setSeeding(_ id: Job.ID, active: Bool) async { state.withLock { $0.seeding.append(active) } }
    func recheck(_ id: Job.ID) async { state.withLock { $0.rechecked.append(id) } }
    func reannounce(_ id: Job.ID) async {}
    func setOptions(_ id: Job.ID, _ options: TorrentOptions) async { state.withLock { $0.options.append((id, options)) } }
    func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress? { state.withLock { $0.snapshots[id] } }
    func settingsDidChange() async { state.withLock { $0.settingsChanges += 1 } }
    func shutDown() async { state.withLock { $0.isShutDown = true } }
    func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async { state.withLock { $0.limits.append((global, perJob)) } }
    func networkDidChange() async { state.withLock { $0.networkChanges += 1 } }
    func checkpoint() async { state.withLock { $0.checkpoints += 1 } }

    func settleMoves(_ jobs: [Job]) async -> [Job.ID: String] { state.withLock { state in state.places.filter { place in jobs.contains { $0.id == place.key } } } }
    func cancelRecheck(_ id: Job.ID) async { state.withLock { $0.cancelledChecks.append(id) } }
    private func work(_ what: String, _ job: Job, _ progress: @Sendable (Double) -> Void = { _ in }) async throws -> TorrentState {
        guard let body = state.withLock({ $0.fileWork }) else { throw TorrentFilesError.notAvailable }
        return try await body(what, job, progress)
    }
    func moveFiles(_ job: Job, to directory: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> TorrentState {
        try await work("move \(directory) \(name ?? "-")", job, progress)
    }
    func renameFile(_ job: Job, _ file: Int, to name: String) async throws -> TorrentState { try await work("rename \(file) \(name)", job) }
    func locateFiles(_ job: Job, at path: String) async throws -> TorrentState { try await work("locate \(path)", job) }
    func reopen(_ job: Job, files: [TorrentFile]) async throws -> TorrentState { try await work("reopen \(files.map(\.wanted))", job) }
    func createTorrent(_ recipe: TorrentRecipe, progress: @escaping @Sendable (Double) -> Void) async throws -> CreatedTorrent {
        guard let created = state.withLock({ $0.created }) else { throw TorrentCreationError.empty }
        return created
    }
    func folderRenamed(_ job: Job, from old: String, to new: String) async { state.withLock { $0.renamedFolders.append((job.id, old, new)) } }
    func filesOnDisk(_ job: Job) async -> [URL] { [URL(filePath: job.finalPath ?? "/nowhere/part", directoryHint: .notDirectory)] }

    // MARK: Script

    func send(_ event: JobEvent, to id: Job.ID) { state.withLock { _ = $0.streams[id]?.yield(event) } }
    func end(_ id: Job.ID) { state.withLock { $0.streams.removeValue(forKey: id)?.finish() } }

    /// The download is complete; seeding goes on inside the client if `seeding` says so.
    func finish(_ job: Job, seeding: SeedingState = .active(since: Date(timeIntervalSince1970: 0))) {
        var state = job.torrent ?? torrent(1)
        state.seeding = seeding
        send(.metadata(state), to: job.id)
        send(.finished(FinishedDownload(jobID: job.id, partPath: "/nowhere/downloads/\(job.name)", bytes: 100)), to: job.id)
        end(job.id)
    }
}

final class FakeTorrentFiles: TorrentFileStoring {
    let files = Mutex<[String: Data]>([:])
    let deleted = Mutex<[String]>([])
    let deletedResumes = Mutex<[String]>([])

    func metainfo(_ infoHash: String) -> Data? { files.withLock { $0[infoHash] } }
    func save(metainfo: Data, _ infoHash: String) throws { files.withLock { $0[infoHash] = metainfo } }
    func delete(_ infoHash: String) {
        files.withLock { $0[infoHash] = nil }
        deleted.withLock { $0.append(infoHash) }
    }
    func deleteResume(_ infoHash: String) { deletedResumes.withLock { $0.append(infoHash) } }
    func fetchDirectory() throws -> URL { URL(filePath: "/nowhere/incoming", directoryHint: .isDirectory) }
}

func hash(_ number: Int) -> String { String(repeating: "0", count: 38) + String(format: "%02x", number) }

func torrent(_ number: Int, trackers: [[String]] = [], isPrivate: Bool = false) -> TorrentState {
    TorrentState(infoHash: hash(number), pieceLength: 10, pieceCount: 10, isPrivate: isPrivate,
                 files: [TorrentFile(path: ["a.bin"], length: 60), TorrentFile(path: ["b.mp4"], length: 40)], trackers: trackers)
}

func torrentDraft(_ number: Int, trackers: [[String]] = [], isPrivate: Bool = false) -> JobDraft {
    JobDraft(url: URL(filePath: "/nowhere/torrents/\(hash(number)).torrent"), origin: .manual, kind: .torrent, name: "torrent\(number)",
             torrent: torrent(number, trackers: trackers, isPrivate: isPrivate))
}

func progress(_ id: Job.ID, _ received: Int64 = 50, rate: Double = 1_000) -> JobEvent {
    .progress(JobProgress(jobID: id, received: received, total: 100, bytesPerSecond: rate, eta: nil, connectionsActive: 1,
                          connectionsTarget: 50, segments: [], sources: [], limiterActive: false))
}

extension Rig {
    func job(_ id: Job.ID) async -> Job? { await queue.allJobs().first { $0.id == id } }
    func addTorrent(_ number: Int = 1) async -> Job.ID { await queue.add([torrentDraft(number)])[0] }
    func activity(_ id: Job.ID) async -> TorrentActivity? { await queue.activities[id]?.torrent }

    func expectTorrents(_ ids: [Job.ID], sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) { torrents.active == Set(ids) }
    }

    /// Completed, and seeding again with the client.
    func complete(_ id: Job.ID, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        torrents.finish(try #require(await job(id), sourceLocation: sourceLocation))
        await expectStatus(id, .completed, sourceLocation: sourceLocation)
        await eventually(sourceLocation: sourceLocation) { torrents.starts(id) == 2 }
    }
}

// MARK: T22

@Test func T22_theSameTorrentIsAddedOnceAndItsTrackersAreMerged() async throws {
    let h = try await Rig()
    let first = await h.queue.submit([torrentDraft(1, trackers: [["http://127.0.0.1:1/a"]])])
    let id = try #require(first[0].addedID)
    await h.expectTorrents([id])
    let second = await h.queue.submit([torrentDraft(1, trackers: [["http://127.0.0.1:1/a", "http://127.0.0.1:2/b"]])])
    #expect(second == [.duplicate(existing: id)])
    #expect(await h.queue.allJobs().count == 1)
    #expect(await h.job(id)?.torrent?.trackers == [["http://127.0.0.1:1/a"], ["http://127.0.0.1:2/b"]])
    // The running client hears of the new tracker by being started again.
    await eventually { h.torrents.state.withLock { $0.started.last?.torrent?.trackers.count } == 2 }
    #expect(await h.status(id) == .running)
}

@Test func T22_aPrivateTorrentKeepsItsOwnTrackers() async throws {
    let h = try await Rig()
    let id = try #require(await h.queue.submit([torrentDraft(1, trackers: [["http://127.0.0.1:1/a"]], isPrivate: true)])[0].addedID)
    let again = await h.queue.submit([torrentDraft(1, trackers: [["http://127.0.0.1:2/b"]])])
    #expect(again == [.duplicate(existing: id)])
    #expect(await h.job(id)?.torrent?.trackers == [["http://127.0.0.1:1/a"]])
}

@Test func T22_aHybridTorrentAddedByItsOtherHashIsADuplicate() async throws {
    let h = try await Rig()
    let long = String(repeating: "0c", count: 32)
    var byV2 = torrentDraft(1)
    byV2.torrent = TorrentState(infoHash: String(long.prefix(40)), metadataComplete: false, infoHashV2: long)
    let id = try #require(await h.queue.submit([byV2])[0].addedID)
    var hybrid = torrentDraft(1)
    hybrid.torrent?.infoHashV2 = long
    hybrid.torrent?.infoHashV1 = hash(1)
    hybrid.torrent?.metaVersion = .hybrid
    try h.torrentFiles.save(metainfo: Data("info".utf8), hash(1))
    #expect(await h.queue.submit([hybrid]) == [.duplicate(existing: id)])
    // The files stay under the name the job began with.
    #expect(await h.job(id)?.torrent?.infoHash == String(long.prefix(40)))
    #expect(h.torrentFiles.metainfo(String(long.prefix(40))) == Data("info".utf8) && h.torrentFiles.metainfo(hash(1)) == nil)
    // Now the version 1 hash is known too.
    #expect(await h.queue.submit([torrentDraft(1)]) == [.duplicate(existing: id)])
    #expect(await h.queue.allJobs().count == 1)
}

// MARK: T23

@Test func T23_torrentsGoToTheClientAndHoldNoSlot() async throws {
    let h = try await Rig { $0.maxRunningJobs = 1 }
    let torrent = await h.addTorrent()
    let file = await h.add()[0]
    await h.expectTorrents([torrent])
    await h.expectActive([file])
    #expect(await h.status(torrent) == .running)
    #expect(await h.status(file) == .running)
    #expect(h.media.state.withLock { $0.started.isEmpty })
}

@Test func T23_theProgressOfATorrentReachesTheJobAndItsActivity() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    h.torrents.state.withLock {
        $0.snapshots[id] = TorrentProgress(jobID: id, phase: .downloading, uploadedBytes: 7, ratio: 0.1, uploadBytesPerSecond: 5,
                                           peersConnected: 3, seedsConnected: 1, peersKnown: 9)
    }
    h.torrents.send(progress(id), to: id)
    await eventually { await h.activity(id)?.peersKnown == 9 }
    #expect(await h.job(id)?.receivedBytes == 50)
    #expect(await h.queue.makeSummary().uploadBytesPerSecond == 5)
    #expect(await h.queue.makeSummary().totalBytesPerSecond == 1_000)
}

@Test func T23_aFinishedTorrentIsCompletedAndSeedsWithoutASlot() async throws {
    let h = try await Rig { $0.maxRunningJobs = 1 }
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    try await h.complete(id)
    #expect(h.torrents.state.withLock { $0.started.last?.status } == .completed)
    #expect(await h.activity(id)?.phase == .seeding)
    let summary = await h.queue.makeSummary()
    #expect(summary.seeding == 1)
    #expect(summary.running == 0)
    // Seeding does not keep the Mac awake.
    #expect(!h.sleep.held)

    let file = await h.add()[0]
    await h.expectActive([file])
}

@Test func T23_seedingEndsWithItsPolicyAndIsNotStartedAgain() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    try await h.complete(id)
    var state = try #require(await h.job(id)?.torrent)
    state.seeding = .stopped(.policyMet)
    state.uploadedBytes = 100
    h.torrents.send(.metadata(state), to: id)
    h.torrents.end(id)
    await eventually { await h.activity(id) == nil }
    await settleTasks()
    #expect(h.torrents.starts(id) == 2)
    #expect(await h.job(id)?.torrent?.uploadedBytes == 100)
    #expect(await h.job(id)?.torrent?.seeding == .stopped(.policyMet))

    // The owner wants more: there is no goal any longer.
    await h.queue.setSeeding([id], active: true)
    await eventually { h.torrents.starts(id) == 3 }
    #expect(await h.job(id)?.torrent?.seedPolicy == .forever)
}

@Test func T23_theOwnerStopsAndStartsSeeding() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    try await h.complete(id)
    await h.queue.setSeeding([id], active: false)
    await h.expectTorrents([])
    #expect(await h.job(id)?.torrent?.seeding == .stopped(.byOwner))
    #expect(await h.status(id) == .completed)
    await h.queue.setSeeding([id], active: true)
    await h.expectTorrents([id])
    // The goal was not reached yet, so it stays.
    #expect(await h.job(id)?.torrent?.seedPolicy == nil)
}

@Test func T23_theScheduleStopsDownloadingAndSeeding() async throws {
    let h = try await Rig(at: "2027-01-05T06:00:00Z") { $0.scheduleWindows = [ScheduleWindow(start: time(23), end: time(7))] }
    let seeding = await h.addTorrent(1)
    await h.expectTorrents([seeding])
    try await h.complete(seeding)
    let loading = await h.addTorrent(2)
    await h.expectTorrents([seeding, loading])

    await h.advance(3600)
    await h.expectWaiting(loading, .schedule)
    await h.expectTorrents([])
    #expect(await h.status(seeding) == .completed)
    #expect(await h.activity(seeding) == nil)

    await h.advance(16 * 3600)
    await h.expectTorrents([seeding, loading])
}

@Test func T23_launchSeedsAgainUnlessThePolicyIsMet() async throws {
    func completed(_ number: Int, _ seeding: SeedingState) -> Job {
        var state = torrent(number)
        state.seeding = seeding
        return Job(kind: .torrent, name: "t\(number)", sources: [Source(url: URL(filePath: "/nowhere/t.torrent"))],
                   destinationDirectory: Rig.folder, finalPath: Rig.folder + "/t\(number)", status: .completed, torrent: state)
    }
    let active = completed(1, .active(since: Date(timeIntervalSince1970: 0)))
    let h = try await Rig(jobs: [active, completed(2, .stopped(.policyMet)), completed(3, .stopped(.byOwner))])
    await h.expectTorrents([active.id])
    await settleTasks()
    #expect(h.torrents.active == [active.id])
    await h.queue.shutDown()
    #expect(h.torrents.state.withLock { $0.isShutDown })
    #expect(h.torrents.active.isEmpty)
}

// MARK: Limits and commands

@Test func fiveTorrentsDownloadAtOnceAndStartNowIgnoresThat() async throws {
    let h = try await Rig()
    var ids: [Job.ID] = []
    for number in 1...7 { ids.append(await h.addTorrent(number)) }
    await h.expectTorrents(Array(ids.prefix(5)))
    #expect(await h.status(ids[5]) == .queued)
    await h.queue.startNow([ids[6]])
    await h.expectTorrents(Array(ids.prefix(5)) + [ids[6]])
}

@Test func tenTorrentsSeedAtOnceAndTheRestWait() async throws {
    let saved = (1...12).map { number in
        Job(kind: .torrent, name: "t\(number)", sources: [Source(url: URL(filePath: "/nowhere/t.torrent"))],
            destinationDirectory: Rig.folder, finalPath: Rig.folder + "/t\(number)", status: .completed, queueIndex: number,
            torrent: torrent(number))
    }
    let h = try await Rig(jobs: saved)
    await h.expectTorrents(saved.prefix(10).map(\.id))
    #expect(await h.activity(saved[11].id)?.isQueuedForSeeding == true)
    await h.queue.setSeeding([saved[0].id], active: false)
    await h.expectTorrents(saved[1...10].map(\.id))
}

@Test func theGlobalLimitIsSharedByUse() {
    // Alone, each kind has all of it.
    #expect(QueueController.torrentShare(of: 1_000, torrents: nil, others: 900) == 0)
    #expect(QueueController.torrentShare(of: 1_000, torrents: 0, others: nil) == 1_000)
    // Both hungry: half each. A torrent without peers leaves the download nearly everything.
    #expect(QueueController.torrentShare(of: 1_000, torrents: 500, others: 500) == 500)
    #expect(QueueController.torrentShare(of: 1_000, torrents: 0, others: 900) == 100)
    #expect(QueueController.torrentShare(of: 1_000, torrents: 900, others: 0) == 900)
    #expect(QueueController.torrentShare(of: .max, torrents: 1, others: 1) > 0)
}

@Test func limitsReachTheClient() async throws {
    let h = try await Rig {
        $0.limitEnabled = true
        $0.globalLimit = 10_000
    }
    let id = await h.addTorrent()
    await h.queue.update(id, .speedLimit(500))
    await eventually { h.torrents.state.withLock { $0.limits.last.map { $0.global == 10_000 && $0.perJob == [id: 500] } } == true }
    let file = await h.add()[0]
    await h.expectActive([file])
    await eventually {
        let torrents = h.torrents.state.withLock { $0.limits.last?.global }
        let engine = await h.engine.limits.last?.global
        return torrents == 5_000 && engine == 5_000
    }
}

@Test func choosingFilesChangesTheSizeAndTellsTheClient() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    var files = torrent(1).files
    files[0].wanted = false
    files[1].priority = 1
    await h.queue.update(id, .torrentFiles(files))
    #expect(await h.job(id)?.totalBytes == 40)
    await eventually { h.torrents.state.withLock { $0.selections } == [files] }
    files[1].wanted = false
    await h.queue.update(id, .torrentFiles(files))
    #expect(await h.job(id)?.totalBytes == 40)
}

@Test func aMagnetLinkGetsItsNameAndFilesFromTheClient() async throws {
    let h = try await Rig()
    let link = "magnet:?xt=urn:btih:\(hash(1))"
    let known = torrent(1)
    h.torrents.state.withLock {
        $0.previews[link] = TorrentPreview(name: hash(1), sourceURL: URL(string: link)!, totalBytes: nil,
                                           state: TorrentState(infoHash: hash(1), magnet: link, metadataComplete: false))
        $0.previews["info"] = TorrentPreview(name: "Real name", sourceURL: URL(filePath: "/x"), totalBytes: 100, state: known)
    }
    let id = await h.queue.add([JobDraft(url: URL(string: link)!, origin: .browser(name: "Test"), kind: .torrent)])[0]
    await h.expectTorrents([id])
    #expect(await h.job(id)?.totalBytes == nil)
    try h.torrentFiles.save(metainfo: Data("info".utf8), hash(1))
    h.torrents.send(.metadata(known), to: id)
    await eventually { await h.job(id)?.name == "Real name" }
    let job = try #require(await h.job(id))
    #expect(job.totalBytes == 100)
    #expect(job.torrent?.files.count == 2)
    #expect(job.torrent?.magnet == link)
}

@Test func removingATorrentDeletesItsFilesAndUndoBringsTheMetainfoBack() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    try h.torrentFiles.save(metainfo: Data("info".utf8), hash(1))
    let job = try #require(await h.job(id))
    await h.queue.remove([id], partFile: .keep)
    #expect(h.torrentFiles.metainfo(hash(1)) == nil)
    #expect(h.torrents.state.withLock { $0.cancelled.last?.deleteFiles } == false)
    await h.queue.insert([job])
    #expect(h.torrentFiles.metainfo(hash(1)) == Data("info".utf8))
    await h.expectTorrents([id])
    await h.queue.remove([id], partFile: .delete)
    #expect(h.torrents.state.withLock { $0.cancelled.last?.deleteFiles } == true)
}

@Test func restartingATorrentStartsItsCountersAgain() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    await h.expectTorrents([id])
    try await h.complete(id)
    await h.queue.restart([id])
    await h.expectStatus(id, .running)
    #expect(h.torrentFiles.deletedResumes.withLock { $0 } == [hash(1)])
    let job = try #require(await h.job(id))
    #expect(job.torrent?.seeding == .notStarted)
    #expect(job.totalBytes == 100)
    #expect(job.finalPath == nil)
}

@Test func aPageCannotMakeMacDMReadAFile() async throws {
    let h = try await Rig()
    let file = JobDraft(url: URL(filePath: "/etc/hosts"), origin: .browser(name: "Test"), kind: .torrent)
    #expect(await h.queue.submit([file])[0].isRejected)
    #expect(await h.queue.allJobs().isEmpty)
}

@Test func theClientHearsOfSleepWakeAndTheNetwork() async throws {
    let h = try await Rig()
    h.conditions.send(.willSleep)
    await eventually { h.torrents.state.withLock { $0.checkpoints } == 1 }
    h.conditions.send(.didWake)
    await eventually { h.torrents.state.withLock { $0.networkChanges } == 1 }
    await h.setNetwork(NetworkState(expensive: true))
    await h.advance(2)
    await eventually { h.torrents.state.withLock { $0.networkChanges } == 2 }
    await h.edit { $0.torrentUploadLimit = 5 }
    await eventually { h.torrents.state.withLock { $0.settingsChanges } == 1 }
}
