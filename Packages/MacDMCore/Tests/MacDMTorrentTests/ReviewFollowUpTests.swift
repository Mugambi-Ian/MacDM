import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// The second part of the review of the torrent client (docs/review-torrent.md). Each test failed before its fix.

private let nowhere = [["http://127.0.0.1:9/a"]]

#if DEBUG
private let isDebugBuild = true
#else
private let isDebugBuild = false
#endif

private extension TorrentSession {
    func greet(_ stream: PlayedStream, _ fixture: TorrentFixture, as name: String) {
        adopt(stream, PeerHandshake(capabilities: [], infoHash: Digest20(fixture.infoHash)!, peerID: PeerID([UInt8](name.utf8))!))
    }

    /// Stops like a killed process once the download is complete, before anybody hears of it.
    /// False when the session ended before it was complete. `watching` is called once no step of
    /// the session can be missed: a download that began earlier could be over unseen.
    func dieWhenFinishing(watching: @Sendable () -> Void) async -> Bool {
        guard await reaches(.finishing, watching: watching) else { return false }
        #if DEBUG
        await abandon()
        return true
        #else
        // A release build cannot stop like a killed process.
        return false
        #endif
    }
}

/// As a client leaves it that was killed before it could record more.
private func record(_ job: Job, _ fixture: TorrentFixture, path: URL, wanted: [Bool], pieces: Bitfield, in folder: TemporaryDirectory) throws {
    let hash = InfoHash(v1: Digest20(fixture.infoHash)!)
    let resume = TorrentResume(infoHash: hash.hex, jobID: job.id, pieces: pieces.data, path: path.path(percentEncoded: false),
                               files: wanted.map { .init(wanted: $0, priority: 0) })
    try TorrentFiles(paths: folder.paths).saveResume(resume, for: hash)
}

private let pair = TorrentFixture.multiple("pair", [.init(["a.bin"], size: 300_000, seed: 1), .init(["b.bin"], size: 200_000, seed: 2)],
                                           pieceLength: 65_536, trackers: nowhere)

private func flip(_ path: String, at offset: UInt64) throws {
    let file = try FileHandle(forUpdating: URL(filePath: path))
    try file.seek(toOffset: offset)
    let byte = try #require(try file.read(upToCount: 1)?.first)
    try file.seek(toOffset: offset)
    try file.write(contentsOf: Data([byte ^ 1]))
    try file.close()
}

private let noPeers = AnnounceResponse(interval: 1_800, peers: [])

@Suite(.serialized) struct ReviewFollowUpTests {
    // MARK: Trackers and web seeds nearby

    /// A torrent from the internet could make the client send requests to a router or to this Mac.
    @Test func trackersNearbyAreShownButNotAsked() async throws {
        let remote = "http://tracker.invalid/announce"
        let nearby = ["http://192.168.1.1/announce", "udp://10.0.0.1:80", "http://127.0.0.1:631/announce", "http://[fe80::1]/announce", "http://printer.local/a"]
        let tracker = FakeTracker { _, _ in noPeers }
        let client = try TestClient(environment: {
            $0.tracker = tracker
            $0.network.refusesNearby = true
        })
        let (job, _) = try await client.seed(TorrentFixture.single("near.bin", size: 100_000, trackers: [nearby + [remote], [nearby[0] + "?2"]]))
        await eventually { tracker.all.contains { $0.address == remote } }
        for _ in 0..<3 { await client.client.reannounce(job.id) }
        let rows = try #require(await client.client.torrentSnapshot(job.id)).trackers
        let refused = rows.filter { $0.status == .failed(TrackerSchedule.refusal) && $0.nextAnnounce == nil }
        #expect(rows.count == 7 && refused.count == 6)
        #expect(rows.first { $0.host == "tracker.invalid" }?.status == .working)

        // One the owner enters is asked, whatever else is on the list, and stays the owner's.
        let list = try #require(await client.client.trackerAddresses(job.id)), mine = "http://192.168.1.9/mine"
        _ = try await client.client.setTrackers(job.id, list + [[mine]])
        await eventually { tracker.all.contains { $0.address == mine } }
        let state = await client.client.session(job.id)?.state()
        #expect(state?.ownTrackers == [mine])
        await client.client.shutDown()
        #expect(Set(tracker.all.map(\.address)) == [remote, mine])

        var restarted = job
        restarted.torrent = state
        let again = FakeTracker { _, _ in noPeers }
        let second = try TestClient(folder: client.folder, environment: {
            $0.tracker = again
            $0.network.refusesNearby = true
        })
        _ = second.client.start(restarted, resume: true)
        await eventually { Set(again.all.map(\.address)) == [remote, mine] }
        await second.client.shutDown()
        #expect(Set(again.all.map(\.address)) == [remote, mine])
    }

    /// Somebody's own network, with its own tracker.
    @Test func aTorrentOfTheLocalNetworkUsesItsTrackers() async throws {
        let tracker = FakeTracker { _, _ in noPeers }
        let client = try TestClient(environment: {
            $0.tracker = tracker
            $0.network.refusesNearby = true
        })
        _ = try await client.seed(TorrentFixture.single("lan.bin", size: 100_000, trackers: [["http://192.168.1.1/a"], ["udp://nas.local:6969"]]))
        await eventually { Set(tracker.all.map(\.address)).count == 2 }
        await client.client.shutDown()
    }

    @Test func webSeedsNearbyBelongToTorrentsNearby() {
        func isRefused(_ trackers: [[String]], own: [String] = []) -> Bool {
            TrackerSchedule(trackers, own: own, refusesNearby: true).isRefused(webSeed: "http://192.168.1.5/f/")
        }
        #expect(isRefused([]) && isRefused([["http://a.test/a"], ["http://10.0.0.1/a"]]))
        #expect(isRefused([["http://10.0.0.1/a"]], own: ["http://10.0.0.1/a"]))
        #expect(!isRefused([["http://10.0.0.1/a"]]))
        #expect(!TrackerSchedule([], refusesNearby: true).isRefused(webSeed: "http://a.test/f/"))
    }

    @Test func aTrackerCannotRedirectToThisMac() async throws {
        let tracker = try await TorrentTracker.start()
        let policy = NetworkPolicy.loopback(allowsHost: { _ in true })
        let client = TrackerClient(session: {
            LoopbackGuard.install(in: $0)
            RemoteStandIn.install(in: $0)
        }, policy: policy, time: .make(ContinuousClock()), userAgent: "Test")
        let request = AnnounceRequest(infoHash: Digest20(Data(repeating: 1, count: 20))!, peerID: .random(), port: 9, uploaded: 0, downloaded: 0, left: 1,
                                      event: .started, key: 1)
        let address = RemoteStandIn.url("announce", ["to": tracker.httpURL + "?" + "info_hash=%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01"
            + "&peer_id=-XX0001-aaaaaaaaaaaa&port=9&uploaded=0&downloaded=0&left=1&compact=1&event=started"]).absoluteString
        await #expect(throws: TrackerError.self) { try await client.announce(request, to: address) }
        #expect(tracker.announces().isEmpty)
    }

    // MARK: Records and files

    /// The app was killed after the files got their final names and before the record said so: everything
    /// seemed to be gone, and the owner was offered to download it again.
    @Test(arguments: [false, true]) func filesThatGotTheirNamesBeforeACrashAreFound(isNameTaken: Bool) async throws {
        let fixture = TorrentFixture.single("named.bin", size: 600_000, trackers: nowhere)
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [] } })
        let job = try await client.job(fixture)
        let final = client.downloads.appending(path: isNameTaken ? "named (1).bin" : "named.bin")
        try FileManager.default.moveItem(at: fixture.write(to: client.folder.url), to: final)
        if isNameTaken { try Data(count: 600_000).write(to: client.downloads.appending(path: "named.bin")) }
        // The last checkpoint was a little earlier.
        var pieces = Bitfield(count: fixture.pieceCount, filled: true)
        pieces[1] = false
        try record(job, fixture, path: client.downloads.appending(path: "named.bin.macdmpart"), wanted: [true], pieces: pieces, in: client.folder)
        let done = try #require(await EventLog(client.client.start(job, resume: true)).finish())
        #expect(done.partPath == final.path(percentEncoded: false))
        #expect(fixture.matches(final))
        #expect(try FileManager.default.contentsOfDirectory(atPath: client.downloads.path(percentEncoded: false)).count == (isNameTaken ? 2 : 1))
        await client.client.shutDown()
    }

    /// What was fetched for a file that nobody wants is deleted at the end, so its share of a piece
    /// cannot be checked any more.
    @Test func filesNextToUnwantedOnesAreFoundToo() async throws {
        let fixture = TorrentFixture.multiple("pair", [.init(["a.bin"], size: 300_000), .init(["b.bin"], size: 300_000, seed: 2)], trackers: nowhere)
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [] } })
        let job = try await client.job(fixture) { $0.torrent?.files[1].wanted = false }
        let folder = try fixture.write(to: client.downloads)
        try FileManager.default.removeItem(at: folder.appending(path: "b.bin"))
        var pieces = Bitfield(count: fixture.pieceCount)
        pieces[0] = true
        pieces[1] = true
        try record(job, fixture, path: client.downloads.appending(path: "pair.macdmpart"), wanted: [true, false], pieces: pieces, in: client.folder)
        let done = try #require(await EventLog(client.client.start(job, resume: true)).finish())
        #expect(done.partPath == folder.path(percentEncoded: false) && fixture.matches(folder, skipping: [1]))
        await client.client.shutDown()
    }

    /// Only in a debug build, which can stop a session like a killed process.
    @Test(.enabled(if: isDebugBuild)) func theRecordIsCompleteBeforeTheFilesGetTheirNames() async throws {
        let fixture = TorrentFixture.single("complete.bin", size: 600_000, trackers: nowhere)
        let seeder = try await ScriptedSeeder.start(fixture) { fixture.data(offset: $0, length: $1) }
        let client = try TestClient(environment: { $0.tracker = FakeTracker { _, _ in noPeers } })
        let job = try await client.job(fixture)
        _ = client.client.start(job, resume: false)
        let session = try #require(client.client.session(job.id))
        // Nobody to download from until the session is watched: on a busy Mac so small a
        // download was over before, and the wait for its last step never ended.
        let (watched, watching) = AsyncStream<Void>.makeStream()
        async let death = session.dieWhenFinishing { watching.yield() }
        for await _ in watched { break }
        do {
            try await client.client.addPeer(job.id, "127.0.0.1", port: Int(seeder.port))
        } catch {
            // Ended here, or the wait for the last step would never be over.
            Issue.record("the seeder was not added: \(error)")
            await client.client.shutDown()
        }
        #expect(await death, "the session ended before the download was complete")
        let store = TorrentFiles(paths: client.folder.paths), hash = InfoHash(v1: Digest20(fixture.infoHash)!)
        await eventually(within: .seconds(20)) { store.loadResume(hash).flatMap { Bitfield(count: fixture.pieceCount, wire: $0.pieces) }?.isComplete == true }
    }

    /// It was seeded as if it were still the same.
    @Test func aFileReplacedWhileMacDMWasClosedIsCheckedBeforeSeeding() async throws {
        let fixture = TorrentFixture.multiple("swap", [.init(["a.bin"], size: 300_000), .init(["b.bin"], size: 300_000, seed: 2)], trackers: nowhere)
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [] } })
        let (job, _) = try await client.seed(fixture)
        await client.client.shutDown()
        let file = client.downloads.appending(path: "swap/b.bin").path(percentEncoded: false)

        // Another time and the same content: checked, and seeded again.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file)
        let second = try TestClient(folder: client.folder, environment: { $0.tracker = FakeTracker.peers { [] } })
        _ = second.client.start(job, resume: true)
        await eventually { await second.client.torrentSnapshot(job.id)?.phase == .seeding }
        await second.client.shutDown()

        try Data(count: 300_000).write(to: URL(filePath: file))
        let third = try TestClient(folder: client.folder, environment: { $0.tracker = FakeTracker.peers { [] } })
        let log = EventLog(third.client.start(job, resume: true))
        await eventually(within: .seconds(60)) { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.damaged))
        await third.client.shutDown()
    }

    /// The hashes were right, so it was downloaded, and then every check and everybody who got it from
    /// us failed: padding is not stored.
    @Test func paddingThatIsNotEmptyIsRefused() async throws {
        let fixture = TorrentFixture.multiple("dirty", [.init(["a.bin"], size: 200_000), .init([".pad", "62144"], size: 62_144, seed: 3, isPadding: true, isDirty: true),
                                                        .init(["b.bin"], size: 200_000, seed: 2)], trackers: nowhere)
        let seeder = try await ScriptedSeeder.start(fixture) { fixture.data(offset: $0, length: $1) }
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [seeder.port] } })
        let log = EventLog(client.client.start(try await client.job(fixture), resume: false))
        await eventually { log.isOver }
        #expect(log.failure == .invalidTorrent("padding files that are not empty"))
        await client.client.shutDown()
    }

    /// Accepted from other peers, and gone at the next start.
    @Test func aLargeInfoDictionaryIsReadAgain() async throws {
        let folder = try TemporaryDirectory(), store = TorrentFiles(paths: folder.paths)
        var info = Data("d6:lengthi16384e4:name1:a12:piece lengthi16384e6:pieces20:".utf8) + Data(count: 20)
        let room = Int(MetadataExchange.maximumSize) - info.count - 1
        let prefix = "1:x\(room - 3 - String(room).utf8.count - 1):"
        info += Data(prefix.utf8) + Data(count: room - prefix.utf8.count) + Data("e".utf8)
        #expect(info.count == Int(MetadataExchange.maximumSize))
        let metainfo = try Metainfo(rawInfo: info, trackers: nowhere, webSeeds: [])
        try store.saveMetainfo(metainfo.torrentFile(), for: metainfo.infoHash)
        let data = try #require(store.loadMetainfo(metainfo.infoHash))
        #expect(try Metainfo(torrentFile: data, isStored: true).infoHash == metainfo.infoHash)
    }

    // MARK: What trackers say

    @Test func whatATrackerSaysIsShownWithoutSecrets() async throws {
        func said(_ text: String) async -> String? {
            let body = "d14:failure reason\(text.utf8.count):\(text)e"
            let policy = NetworkPolicy.loopback(allowsHost: { _ in true })
            let client = TrackerClient(session: {
                LoopbackGuard.install(in: $0)
                RemoteStandIn.install(in: $0)
            }, policy: policy, time: .make(ContinuousClock()), userAgent: "Test")
            let request = AnnounceRequest(infoHash: Digest20(Data(repeating: 1, count: 20))!, peerID: .random(), port: 9, uploaded: 0, downloaded: 0, left: 1,
                                          event: .started, key: 1)
            let address = RemoteStandIn.url("0123456789abcdef/announce", ["body": body, "passkey": "S3cret+Key"]).absoluteString
            do {
                _ = try await client.announce(request, to: address)
                return nil
            } catch { return (error as? TrackerError)?.message }
        }
        #expect(await said("Unregistered torrent: do not announce so often") == "Unregistered torrent: do not announce so often")
        #expect(await said("Passkey 0123456789ABCDEF is banned") == "Passkey \u{2026} is banned")
        #expect(await said("Key S3cret%2BKey or S3cret+Key") == "Key \u{2026} or \u{2026}")
        #expect(await said(String(repeating: "x", count: 195) + "0123456789abcdef")?.contains("01234") == false)
        #expect(await said(String(repeating: "x", count: 500))?.count == 200)
    }

    // MARK: Hostile peers

    /// One peer that says it has everything ended super-seeding for good.
    @Test func superSeedingIsNotEndedByOneClaim() async throws {
        let fixture = TorrentFixture.single("super.bin", size: 8 * 65_536, pieceLength: 65_536, trackers: nowhere)
        let client = try TestClient(clock: ManualClock(), environment: { $0.tracker = FakeTracker.peers { [] } })
        var job = try await client.seedJob(fixture)
        job.torrent?.options.superSeeding = true
        _ = client.client.start(job, resume: true)
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        let session = try #require(client.client.session(job.id))
        for _ in 0..<3 {
            let liar = PlayedStream(2)
            await session.connect(liar, fixture)
            liar.say(ScriptedPeer.frame(5, Data([0xFF])))
            await eventually { liar.isClosed }
        }
        #expect(await session.superSeeder != nil)
        #expect(await session.options.superSeeding)
        let other = PlayedStream(3)
        await session.connect(other, fixture)
        other.say(ScriptedPeer.frame(5, Data([0xFF])))
        await eventually { await session.superSeeder == nil }
        await client.client.shutDown()
    }

    /// Whoever used the id of a connected peer could take its place or keep it out.
    @Test func aPeerIDIsNoProofOfIdentity() async throws {
        let fixture = TorrentFixture.single("double.bin", size: 100_000, trackers: nowhere)
        let name = "~~~~~~~~~~~~~~~~~~~~"
        let victim = try await ScriptedSeeder.start(fixture, peerID: name) { _, _ in nil }
        let client = try TestClient(environment: { $0.tracker = FakeTracker.peers { [victim.port] } })
        let job = try await client.job(fixture)
        _ = client.client.start(job, resume: false)
        await eventually { await client.client.session(job.id)?.readyPorts == [victim.port] }
        let session = try #require(client.client.session(job.id))
        let impostor = PlayedStream(2)
        await session.greet(impostor, fixture, as: name)
        #expect(await session.readyPorts.contains(victim.port))
        await client.client.shutDown()
    }

    /// With one slot nobody new ever got a first piece.
    @Test func oneUploadSlotGoesRound() {
        var choker = Choker()
        let peers = [5.0, 1, 0].enumerated().map { Choker.Candidate(id: $0.offset, rate: $0.element, isSnubbed: false) }
        var turns: [SourceID: Int] = [:]
        for round in 0..<180 {
            let chosen = choker.choose(peers, slots: 1, now: .seconds(10 * round))
            #expect(chosen.count == 1)
            for id in chosen { turns[id, default: 0] += 1 }
        }
        #expect(turns[0] ?? 0 >= 100 && turns[1] ?? 0 > 0 && turns[2] ?? 0 > 0)
    }

    // MARK: Blocklist

    private func listed(_ folder: TemporaryDirectory, _ text: String) throws -> URL {
        let url = folder.url.appending(path: UUID().uuidString)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// A stored list that could not be read any more was no list, so everybody got through.
    @Test(arguments: [true, false]) func aListThatCannotBeReadLetsNobodyThrough(isThere: Bool) async throws {
        let (folder, clock) = (try TemporaryDirectory(), ManualClock())
        let answer = Mutex(Data("5.5.5.5\n".utf8)), isReachable = Mutex(false)
        func client() throws -> TestClient {
            try TestClient(folder: folder, clock: clock) {
                $0.torrentBlocklistEnabled = true
                $0.torrentBlocklistURL = "http://127.0.0.1:9/list"
            } environment: {
                $0.fetchBlocklist = { _, _ in
                    guard isReachable.withLock({ $0 }) else { throw BlocklistError.notReachable }
                    return answer.withLock { $0 }
                }
            }
        }
        isReachable.withLock { $0 = true }
        let first = try client()
        await eventually { await first.client.blocklistStatus().rangeCount == 1 }
        await first.client.shutDown()
        isReachable.withLock { $0 = false }

        let list = folder.paths.dataDirectory.appending(path: "blocklist.dat")
        if isThere { try Data("nonsense".utf8).write(to: list) } else { try FileManager.default.removeItem(at: list) }
        let second = try client()
        let other = PeerAddress(host: "9.9.9.9", port: 1)!
        // What is wrong with the stored list is shown, not that another one could not be fetched.
        await eventually { await second.client.blocklistStatus().refusesEverybody }
        await #expect(throws: BlocklistError.notReachable) { try await second.client.refreshBlocklist() }
        #expect(await second.client.blocklistStatus().lastError == (isThere ? .noRanges : .cannotRead))
        #expect(second.client.blocklist.blocks(other))
        #expect(await second.client.blocklistStatus().refusesEverybody)
        isReachable.withLock { $0 = true }
        try await second.client.refreshBlocklist()
        #expect(!second.client.blocklist.blocks(other) && second.client.blocklist.blocks(PeerAddress(host: "5.5.5.5", port: 1)!))
        #expect(await !second.client.blocklistStatus().refusesEverybody)

        // The owner can also do without.
        try Data("nonsense".utf8).write(to: list)
        await second.client.shutDown()
        // Out of reach before the client starts: one that fetched a good list first refuses nobody.
        isReachable.withLock { $0 = false }
        let third = try client()
        await eventually { await third.client.blocklistStatus().refusesEverybody }
        // Turned off, it is out of the way too, and turned on it is as before.
        await third.changeSettings { $0.torrentBlocklistEnabled = false; $0.torrentBlocklistURL = "" }
        #expect(!third.client.blocklist.blocks(other))
        await third.changeSettings { $0.torrentBlocklistEnabled = true }
        #expect(third.client.blocklist.blocks(other))
        #expect(await third.client.blocklistStatus().lastError == .noRanges)
        await third.client.removeBlocklist()
        #expect(!third.client.blocklist.blocks(other))
        await third.client.shutDown()
    }

    /// Lines of the DAT format were left out, which is a list that blocks nothing.
    @Test func theDATFormatIsRead() throws {
        let text = """
        # comment
        001.002.003.000 - 001.002.003.255 , 000 , Some name, with-dashes 1.1.1.1
        004.000.000.000 - 004.000.000.009 , 127 , b
        005.000.000.000 - 005.000.000.009 , 128 , allowed by its level
        6.0.0.0-6.0.0.1,100,c
        7.0.0.0 - 7.0.0.1
        Bar, Inc:8.0.0.0-8.0.0.1
        """
        let list = try IPBlocklist(Data(text.utf8))
        func blocks(_ host: String) -> Bool { list.contains(PeerAddress(host: host, port: 1)!) }
        for host in ["1.2.3.0", "1.2.3.255", "4.0.0.9", "6.0.0.1", "7.0.0.0", "8.0.0.1"] { #expect(blocks(host), "\(host)") }
        for host in ["1.1.1.1", "5.0.0.1", "1.2.4.0"] { #expect(!blocks(host), "\(host)") }
        #expect(list.rangeCount == 5 && list.ignoredLines == 0)
    }

    // MARK: Commands while a torrent opens

    /// "Check Files" was dropped, and renaming refused, for a torrent that was shown as seeding.
    @Test func commandsWaitUntilTheTorrentIsOpen() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        var job = try await client.seedJob(pair)
        let path = try #require(job.finalPath)
        var log = EventLog(client.client.start(job, resume: true))
        await client.client.recheck(job.id)
        var state = try await client.client.renameFile(job, 0, to: "new.bin")
        #expect(state.files[0].path == ["new.bin"] && FileManager.default.fileExists(atPath: path + "/new.bin"))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        await client.client.pause(job.id)
        job.torrent = log.lastState

        // The owner vouched for the files, so nothing but "Check Files" finds this.
        try flip(path + "/new.bin", at: 10)
        TorrentFiles(paths: client.folder.paths).deleteResume(InfoHash(v1: Digest20(pair.infoHash)!))
        job.torrent?.options.skipsCheck = true
        log = EventLog(client.client.start(job, resume: true))
        state = try await client.client.renameFile(job, 1, to: "b2.bin")
        #expect(state.files[1].path == ["b2.bin"] && !log.isOver)
        await client.client.pause(job.id)
        TorrentFiles(paths: client.folder.paths).deleteResume(InfoHash(v1: Digest20(pair.infoHash)!))
        job.torrent = state
        log = EventLog(client.client.start(job, resume: true))
        await client.client.recheck(job.id)
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.damaged))
        await client.client.shutDown()
    }

    /// The queue cannot tell an old report from a new one by itself.
    @Test func superSeedingIsReportedWhenItWasChanged() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        let job = try await client.seedJob(pair)
        let log = EventLog(client.client.start(job, resume: true))
        for isOn in [true, false, true] {
            await client.client.setOptions(job.id, TorrentOptions(superSeeding: isOn))
            await eventually { log.lastState?.options.superSeeding == isOn }
        }
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        #expect(await client.client.session(job.id)?.superSeeder != nil && log.lastState?.options.superSeeding == true)
        await client.client.shutDown()
    }

    // MARK: Missing or damaged

    /// Missing files counted as damaged and were downloaded again, although the owner may still have them.
    @Test(arguments: [true, false]) func filesThatAreGoneAreMissingNotDamaged(all: Bool) async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        var (job, log) = try await client.seed(pair)
        let path = try #require(job.finalPath), elsewhere = client.folder.url.path(percentEncoded: false) + "elsewhere"
        let (from, to) = all ? (path, elsewhere) : (path + "/b.bin", elsewhere)
        try FileManager.default.moveItem(atPath: from, toPath: to)
        // One that is damaged does not hide the one that is missing.
        if !all { try flip(path + "/a.bin", at: 10) }
        await client.client.recheck(job.id)
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.filesMissing))

        // Found again. What was damaged meanwhile is noticed then.
        if !all { try FileManager.default.moveItem(atPath: to, toPath: from) }
        let state = try await client.client.locateFiles(job, at: all ? elsewhere : path)
        job.finalPath = state.path
        log = EventLog(client.client.start(job, resume: true))
        if all {
            await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        } else {
            await eventually { log.isOver }
            #expect(log.lastState?.seeding == .stopped(.damaged))
        }
        await client.client.shutDown()
    }

    /// A file that is too short or too long is there. Only what is wrong with it is downloaded.
    @Test(arguments: [-1, 1], [true, false]) func aFileOfTheWrongSizeIsDamagedNotMissing(change: Int, isRunning: Bool) async throws {
        let seeder = try TestClient()
        try await seeder.seed(pair)
        let port = try #require(seeder.client.portStatus.listening)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var (job, log) = try await client.seed(pair)
        let path = try #require(job.finalPath)
        if !isRunning { await client.client.pause(job.id) }
        let file = try FileHandle(forUpdating: URL(filePath: path + "/a.bin"))
        try file.truncate(atOffset: UInt64(300_000 + change))
        try file.close()
        if isRunning { await client.client.recheck(job.id) } else { log = EventLog(client.client.start(job, resume: true)) }
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.damaged))
        // As the queue does it.
        job.torrent = try await client.client.reopen(job, files: try #require(job.torrent?.files))
        job.torrent?.seeding = .notStarted
        job.status = .running
        job.finalPath = nil
        log = EventLog(client.client.start(job, resume: true))
        #expect(await log.finish()?.partPath == path && pair.matches(URL(filePath: path)))
        #expect(log.lastState?.downloadedBytes == (change < 0 ? 65_536 : 0))
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func filesAreLocatedWhileTheClientSaysGoodbye() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        let job = try await client.seedJob(pair)
        let elsewhere = client.folder.url.path(percentEncoded: false) + "elsewhere"
        let events = client.client.start(job, resume: true)
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .seeding }
        try FileManager.default.moveItem(atPath: try #require(job.finalPath), toPath: elsewhere)
        await client.client.recheck(job.id)
        for await event in events {
            guard case .metadata(let state) = event, state.seeding == .stopped(.filesMissing) else { continue }
            #expect(try await client.client.locateFiles(job, at: elsewhere).path == elsewhere)
        }
        await client.client.shutDown()
    }

    // MARK: Add Peer and Ban Peer

    @Test func thePeersOfTheOwner() async throws {
        let seeder = try TestClient()
        try await seeder.seed(pair)
        let port = Int(try #require(seeder.client.portStatus.listening))
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        let job = try await client.job(pair) { $0.speedLimit = 1 << 16 }
        await #expect(throws: PeerCommandError.notActive) { try await client.client.addPeer(job.id, "127.0.0.1", port: port) }
        let log = EventLog(client.client.start(job, resume: false))
        // Also while the torrent opens.
        try await client.client.addPeer(job.id, " 127.0.0.1 ", port: port)
        await eventually { await client.client.torrentSnapshot(job.id)?.peersConnected == 1 }

        let row = try #require(await client.client.torrentSnapshot(job.id)?.peers.first)
        #expect(row.address == "127.0.0.1:\(port)" && row.source == nil)
        try await client.client.banPeer("127.0.0.1", port: port)
        #expect(await client.client.torrentSnapshot(job.id)?.peersConnected == 0)
        #expect(await client.client.bannedPeers().map(\.address) == [row.address])
        await #expect(throws: PeerCommandError.isBanned) { try await client.client.addPeer(job.id, "127.0.0.1", port: port) }
        #expect(await client.client.session(job.id)?.known.isEmpty == true && !log.isOver)

        await client.client.unban(row.address)
        try await client.client.addPeer(job.id, "127.0.0.1", port: port)
        await eventually { await client.client.torrentSnapshot(job.id)?.peersConnected == 1 }
        await client.client.setLimits(global: nil, perJob: [:])
        #expect(await log.finish() != nil)
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func whomTheOwnerCannotAdd() async throws {
        let client = try TestClient { _ in } environment: {
            $0.tracker = FakeTracker { _, _ in noPeers }
            // Asked before the guard of all tests, which would count the address below as one that was contacted.
            $0.network.allowsPeer = { $0.isLoopback }
        }
        let secret = TorrentFixture.single("secret.bin", size: 100_000, trackers: nowhere, isPrivate: true)
        let (open, _) = try await client.seed(pair), (closed, _) = try await client.seed(secret)
        for (address, port) in [("", 1), ("example.invalid", 1), ("1.2.3", 1), ("1", 1), ("127.0.0.1", 0), ("127.0.0.1", 65_536), ("127.0.0.1", -1), ("0.0.0.0", 1),
                                ("224.0.0.1", 1), ("::", 1), ("ff02::1", 1), ("fe80::1%en0", 1), ("127.0.0.1:5", 1)] {
            await #expect(throws: PeerCommandError.invalidAddress, "\(address) \(port)") { try await client.client.addPeer(open.id, address, port: port) }
            await #expect(throws: PeerCommandError.invalidAddress, "\(address) \(port)") { try await client.client.banPeer(address, port: port) }
        }
        // Not for the policy of the tests, which knows only this Mac.
        await #expect(throws: PeerCommandError.invalidAddress) { try await client.client.addPeer(open.id, "9.9.9.9", port: 1) }
        await #expect(throws: PeerCommandError.isPrivate) { try await client.client.addPeer(closed.id, "127.0.0.1", port: 9) }
        #expect(await client.client.session(closed.id)?.known.isEmpty == true)

        let list = client.folder.url.appending(path: "list.txt")
        try Data("127.0.0.0/8\n".utf8).write(to: list)
        try await client.client.importBlocklist(list)
        await client.changeSettings { $0.torrentBlocklistEnabled = true }
        await #expect(throws: PeerCommandError.isBlocked) { try await client.client.addPeer(open.id, "127.0.0.1", port: 9) }
        // Whoever is banned needs no torrent, and stays out by every port.
        try await client.client.banPeer("[2001:db8::1]", port: 5)
        #expect(await client.client.bannedPeers().map(\.address) == ["2001:db8::1"])
        await client.client.shutDown()
        #expect(PeerAddress(entered: "127.0.0.1", port: 9).map(NetworkPolicy.live.allowsPeer) == false)
    }

    // MARK: Files of others, and the proxy

    /// Where upper and lower case are different names, "A.bin" can be somebody's own file.
    @Test func aRenameThatChangesOnlyTheCaseReplacesNothing() async throws {
        let volume = try await TestVolume("Case-sensitive APFS")
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        var (job, _) = try await client.seed(pair)
        job.torrent = try await client.client.moveFiles(job, to: volume.path, name: nil) { _ in }
        job.finalPath = job.torrent?.path
        let folder = try #require(job.finalPath), mine = URL(filePath: folder + "/A.bin")
        try Data("mine".utf8).write(to: mine)
        await #expect(throws: TorrentFilesError.nameTaken("A.bin")) { try await client.client.renameFile(job, 0, to: "A.bin") }
        #expect(try Data(contentsOf: mine) == Data("mine".utf8) && FileManager.default.fileExists(atPath: folder + "/a.bin"))
        try FileManager.default.removeItem(at: mine)
        job.torrent = try await client.client.renameFile(job, 0, to: "A.bin")
        #expect(FileManager.default.fileExists(atPath: folder + "/A.bin") && !FileManager.default.fileExists(atPath: folder + "/a.bin"))
        await client.client.shutDown()
        await volume.detach()
    }

    /// With a proxy that cannot be used, torrents contact nothing. The server of the blocklist was asked directly.
    @Test func theBlocklistIsNotFetchedAroundTheProxy() async throws {
        let fetches = Mutex(0)
        let client = try TestClient {
            $0.torrentUseProxy = true
            $0.proxy = "ftp://127.0.0.1:1"
            $0.torrentBlocklistEnabled = true
            $0.torrentBlocklistURL = "http://127.0.0.1:9/list"
        } environment: {
            $0.fetchBlocklist = { _, _ in
                fetches.withLock { $0 += 1 }
                return Data("5.5.5.5\n".utf8)
            }
        }
        await #expect(throws: BlocklistError.notReachable) { try await client.client.refreshBlocklist() }
        #expect(fetches.withLock { $0 } == 0)
        await client.changeSettings { $0.torrentUseProxy = false }
        try await client.client.refreshBlocklist()
        #expect(fetches.withLock { $0 } > 0)
        await client.client.shutDown()
    }

    /// Moving a torrent that rests must keep the sizes and times, or nothing is compared at the next start.
    @Test func aFileReplacedAfterAMoveIsNoticedToo() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        var (job, _) = try await client.seed(pair)
        await client.client.pause(job.id)
        let elsewhere = client.folder.url.appending(path: "elsewhere", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        job.torrent = try await client.client.moveFiles(job, to: elsewhere.path(percentEncoded: false), name: nil) { _ in }
        job.finalPath = job.torrent?.path
        try flip(try #require(job.finalPath) + "/a.bin", at: 10)
        let log = EventLog(client.client.start(job, resume: true))
        await eventually { log.isOver }
        #expect(log.lastState?.seeding == .stopped(.damaged))
        await client.client.shutDown()
    }

    /// The pause of a speed limit was counted from when its task began to sleep.
    @Test func aPauseThatIsOverEndsAtOnce() async throws {
        let clock = ManualClock()
        let client = try TestClient(clock: clock) { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        let job = try await client.job(pair)
        _ = client.client.start(job, resume: false)
        let session = try #require(client.client.session(job.id))
        let start = await session.now
        await clock.advance(by: .seconds(5))
        let isOver = Mutex(false)
        await session.after(.seconds(1), since: start) { _ in isOver.withLock { $0 = true } }
        // The clock stands still.
        await eventually { isOver.withLock { $0 } }
        async let end: Void = client.client.shutDown()
        for _ in 0..<5 { await clock.advance(by: .seconds(1)) }
        await end
    }
}
