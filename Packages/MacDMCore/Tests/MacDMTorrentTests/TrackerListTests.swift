import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

// Scrape (BEP 48), the owner's tracker list, and what the torrent file says about itself.

private let none = AnnounceResponse(interval: 1_800, peers: [])

struct TrackerListTests {
    // MARK: Scrape

    /// The examples printed in BEP 48.
    @Test(arguments: [("http://example.com/announce", "http://example.com/scrape"), ("http://example.com/x/announce", "http://example.com/x/scrape"),
                      ("http://example.com/announce.php", "http://example.com/scrape.php"), ("http://example.com/a", nil),
                      ("http://example.com/announce?x2%0644", "http://example.com/scrape?x2%0644"), ("http://example.com/announce?x=2/4", nil),
                      ("http://example.com/x%064announce", nil), ("http://announce", nil), ("announce", nil)] as [(String, String?)])
    func scrapeAddress(announce: String, scrape: String?) { #expect(Scrape.address(for: announce) == scrape) }

    /// Every torrent client asks the repository's tracker, over HTTP and UDP, and sees its own numbers.
    @Test(arguments: ["http", "udp"]) func T54_scrapeTellsCountsWithoutAnnouncing(kind: String) async throws {
        let tracker = try await TorrentTracker.start()
        let address = kind == "http" ? tracker.httpURL : tracker.udpURL
        let fixture = TorrentFixture.single("scrape.bin", size: 300_000, trackers: [[address]])
        let hash = try #require(Digest20(fixture.infoHash))
        let policy = NetworkPolicy.loopback(allowsHost: { LoopbackGuard.allows(host: $0) })
        let client = TrackerClient(session: { LoopbackGuard.install(in: $0) }, policy: policy, time: .make(ContinuousClock()), userAgent: "Test")
        // Nobody has announced: zeros, or an empty answer, and never an error.
        let before = try await client.scrape([hash], at: address)
        #expect(before.combined == (kind == "http" ? nil : .init(seeds: 0, leechers: 0, completed: 0)))
        #expect(tracker.announces().isEmpty)
        // Somebody comes and goes, so that the tracker knows the torrent before the clients ask.
        let visitor = PeerID.random()
        for event in [AnnounceEvent.started, .stopped] {
            _ = try await client.announce(AnnounceRequest(infoHash: hash, peerID: visitor, port: 9, uploaded: 0, downloaded: 0, left: 1, event: event, key: 1), to: address)
        }

        let seeder = try TestClient()
        let (seeding, _) = try await seeder.seed(fixture)
        await eventually { tracker.announces().count == 3 }
        let leecher = try TestClient()
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        try #require(await log.finish() != nil)
        await eventually { tracker.announces().filter { $0.event == "stopped" }.count == 2 }
        // The tracker writes its log before it counts.
        let unknown = Digest20(Data(repeating: 9, count: 20))!
        await eventually {
            (try? await client.scrape([hash, unknown], at: address))?.torrents[hash] == .init(seeds: 1, leechers: 0, completed: 1)
        }

        // The seeder scraped too (the leecher may have been too quick), and no scrape is an announce.
        await eventually { tracker.scrapes().count >= 3 }
        #expect(tracker.scrapes().allSatisfy { $0.scrape == kind && $0.info_hashes.first == fixture.infoHashHex })
        #expect(tracker.announces().map(\.event).sorted() == ["completed", "started", "started", "started", "stopped", "stopped"])
        await eventually { await seeder.client.torrentSnapshot(seeding.id)?.trackers.first?.completed != nil }
        #expect(await seeder.client.torrentSnapshot(seeding.id)?.trackers.first?.status == .working)
        await seeder.client.shutDown()
        await leecher.client.shutDown()
    }

    private static func hybrid(_ trackers: [[String]]) -> TorrentFixture {
        .version2("both.bin", [.init(["both.bin"], size: 300_000)], .hybrid, trackers: trackers)
    }

    /// A hybrid torrent has two swarms: one request asks for both.
    @Test(arguments: ["http", "udp"]) func T54_hybridTorrentsAreScrapedUnderBothHashes(kind: String) async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = Self.hybrid([[kind == "http" ? tracker.httpURL : tracker.udpURL]])
        let hashes = [fixture.infoHashHex, String(fixture.infoHashV2Hex.prefix(40))]
        // It must be there before the scrape, or an HTTP tracker has nothing to say.
        let policy = NetworkPolicy.loopback(allowsHost: { LoopbackGuard.allows(host: $0) })
        let visitor = TrackerClient(session: { LoopbackGuard.install(in: $0) }, policy: policy, time: .make(ContinuousClock()), userAgent: "Test")
        for (index, hash) in hashes.enumerated() {
            for number in 0...index {
                _ = try await visitor.announce(AnnounceRequest(infoHash: Digest20(hex: hash)!, peerID: .random(), port: UInt16(9 + number), uploaded: 0, downloaded: 0,
                                                               left: 1, event: .started, key: 1), to: fixtureAddress(fixture))
            }
        }
        let client = try TestClient()
        let (job, _) = try await client.seed(fixture)
        await eventually { !tracker.scrapes().isEmpty }
        #expect(tracker.scrapes().allSatisfy { $0.info_hashes == hashes })
        // One leecher in one swarm and two in the other: the larger number, not three.
        await eventually { await client.client.torrentSnapshot(job.id)?.trackers.first?.leechers == 2 }
        await client.client.shutDown()
    }

    private func fixtureAddress(_ fixture: TorrentFixture) throws -> String { try #require(Metainfo(torrentFile: fixture.metainfo).trackers.first?.first) }

    @Test func T55_aRemovedTrackerIsToldForBothHashes() async throws {
        let (a, b) = ("http://127.0.0.1:1/announce", "http://127.0.0.1:2/announce")
        let tracker = FakeTracker { _, _ in none }
        let client = try TestClient(environment: { $0.tracker = tracker })
        let fixture = Self.hybrid([[a], [b]])
        let (job, _) = try await client.seed(fixture)
        let hashes = [fixture.infoHashHex, String(fixture.infoHashV2Hex.prefix(40))].sorted()
        func said(_ event: AnnounceEvent, to address: String) -> [String] {
            tracker.all.filter { $0.request.event == event && $0.address == address }.map(\.request.infoHash.hex).sorted()
        }
        await eventually { await client.client.torrentSnapshot(job.id)?.trackers.allSatisfy { $0.status == .working } == true }
        #expect(try await client.client.setTrackers(job.id, [[b]]) == [[b]])
        await eventually { said(.stopped, to: a) == hashes }
        await client.client.shutDown()
        #expect(said(.stopped, to: a) == hashes && said(.stopped, to: b) == hashes)
    }

    @Test func refusedScrapesAreNotShown() async throws {
        let tracker = try await TorrentTracker.start(["--no-scrape"])
        let fixture = TorrentFixture.single("noscrape.bin", size: 100_000, trackers: [[tracker.httpURL], [tracker.udpURL]])
        let client = try TestClient()
        let (job, _) = try await client.seed(fixture)
        await eventually { await client.client.torrentSnapshot(job.id)?.trackers.allSatisfy { $0.status == .working } == true }
        await eventually { !tracker.scrapes().isEmpty }
        #expect(await client.client.torrentSnapshot(job.id)?.trackers.allSatisfy { $0.status == .working && $0.completed == nil } == true)
        await client.client.shutDown()
    }

    @Test func scrapesAreFarApart() throws {
        var schedule = TrackerSchedule([["http://a.test/announce", "http://b.test/other"], ["udp://c.test:3"]], shuffle: { _ in })
        let announces = schedule.due(.zero)
        #expect(schedule.dueScrapes(.zero) == ["http://a.test/announce", "udp://c.test:3"])
        #expect(schedule.dueScrapes(.seconds(9_999)).isEmpty)
        let hash = try #require(Digest20(Data(repeating: 1, count: 20)))
        schedule.scraped("http://a.test/announce", .init(torrents: [hash: .init(seeds: 5, leechers: 6, completed: 7)], minimumInterval: 3_600), now: .zero)
        schedule.scraped("udp://c.test:3", nil, now: .zero)
        #expect(schedule.dueScrapes(.seconds(15 * 60 - 1)).isEmpty)
        #expect(schedule.dueScrapes(.seconds(15 * 60)) == ["udp://c.test:3"])
        #expect(schedule.dueScrapes(.seconds(3_600)) == ["http://a.test/announce"])
        let rows = schedule.rows(.zero)
        #expect(rows[0].seeds == 5 && rows[0].leechers == 6 && rows[0].completed == 7 && rows[2].seeds == nil)
        // Announces are where they were.
        #expect(rows[0].status == .announcing && schedule.due(.seconds(9_999)).isEmpty)
        #expect(announces.count == 2)
    }

    @Test func scrapeAnswers() throws {
        let (one, two) = (Digest20(Data(repeating: 1, count: 20))!, Digest20(Data(repeating: 2, count: 20))!)
        func file(_ hash: Digest20, _ text: String) -> Data { Data("20:".utf8) + hash.bytes + Data(text.utf8) }
        let body = Data("d5:filesd".utf8) + file(one, "d8:completei5e10:downloadedi50e10:incompletei10ee") + file(two, "d8:completei9e10:incompletei-1ee") + Data("ee".utf8)
        let answer = try Scrape.parse(body, [one, two]).get()
        #expect(answer.torrents == [one: .init(seeds: 5, leechers: 10, completed: 50), two: .init(seeds: 9)])
        // The two swarms of a hybrid torrent share peers.
        #expect(answer.combined == .init(seeds: 9, leechers: 10, completed: 50))
        #expect(try Scrape.parse(Data("d5:filesdee".utf8), [one]).get().combined == nil)
        #expect(throws: TrackerError.self) { try Scrape.parse(Data("d14:failure reason2:noe".utf8), [one]).get() }
        for bad in ["", "le", "de", "d5:filesi1ee", "<html>"] { #expect(throws: (any Error).self) { try Scrape.parse(Data(bad.utf8), [one]).get() } }
        // UDP: 12 bytes for each hash, all of them.
        let packet = Data([0, 0, 0, 2, 1, 2, 3, 4]) + Data([0, 0, 0, 5, 0, 0, 0, 50, 0, 0, 0, 10])
        #expect(try UDPTracker.parseScrape(packet, [one]).torrents == [one: .init(seeds: 5, leechers: 10, completed: 50)])
        #expect(throws: TrackerError.self) { try UDPTracker.parseScrape(packet, [one, two]) }
        #expect(throws: TrackerError.self) { try UDPTracker.parseScrape(packet.dropLast(), [one]) }
        #expect(UDPTracker.scrapePacket([one, two], Data(repeating: 7, count: 8), 0x0102_0304)
            == Data(repeating: 7, count: 8) + Data([0, 0, 0, 2, 1, 2, 3, 4]) + one.bytes + two.bytes)
    }

    // MARK: The owner's list

    @Test func T55_editingKeepsWhatIsKnown() {
        var schedule = TrackerSchedule([["http://a.test/1", "http://b.test/2"], ["http://c.test/3"]], shuffle: { _ in })
        let first = schedule.due(.zero)
        schedule.succeeded(first[0], AnnounceResponse(interval: 1_800, peers: [], seeds: 4), now: .zero)
        // C is still being asked while the list changes: C moves up, B goes to its own tier, D is new.
        #expect(schedule.replace([["http://c.test/3"], ["http://a.test/1"], ["http://b.test/2", "http://d.test/4"]], now: .seconds(10)).isEmpty)
        #expect(schedule.rows(.seconds(10)).map(\.status) == [.announcing, .working, .notContacted, .notContacted])
        #expect(schedule.rows(.seconds(10))[1].seeds == 4)
        #expect(schedule.due(.seconds(10)).map(\.address) == ["http://b.test/2"])
        schedule.succeeded(first[1], none, now: .seconds(11))
        #expect(schedule.rows(.seconds(11))[0].status == .working)
        // A keeps its timetable.
        #expect(schedule.due(.seconds(1_799)).isEmpty)
        #expect(schedule.due(.seconds(1_800)).map(\.address) == ["http://a.test/1"])

        // Those that know us and go are told; those that never answered are not.
        let gone = schedule.replace([["http://c.test/3"]], now: .seconds(20))
        #expect(gone.map(\.address) == ["http://a.test/1"] && gone.map(\.event) == [.stopped])
        // An answer from one that is gone changes nothing.
        schedule.succeeded(first[0], none, now: .seconds(21))
        schedule.failed(first[0], "x", now: .seconds(21))
        #expect(schedule.addresses == [["http://c.test/3"]] && !schedule.contains("http://a.test/1"))
        // A new first choice in a tier that works is asked at once.
        _ = schedule.replace([["http://new.test/", "http://c.test/3"]], now: .seconds(30))
        #expect(schedule.due(.seconds(30)).map(\.address) == ["http://new.test/"])
        #expect(schedule.replace([], now: .seconds(40)).map(\.address) == ["http://c.test/3"] && schedule.isEmpty)
    }

    @Test func T55_addRemoveAndReorderWhileRunning() async throws {
        let (a, b, c) = ("http://127.0.0.1:1/announce", "http://127.0.0.1:2/announce", "udp://127.0.0.1:3")
        let tracker = FakeTracker { _, _ in none }
        let client = try TestClient(environment: { $0.tracker = tracker })
        let fixture = TorrentFixture.single("list.bin", size: 100_000, trackers: [[a], [b]])
        let (job, log) = try await client.seed(fixture)
        func addresses(_ event: AnnounceEvent) -> [String] { tracker.all.filter { $0.request.event == event }.map(\.address).sorted() }
        await eventually { await client.client.torrentSnapshot(job.id)?.trackers.allSatisfy { $0.status == .working } == true }
        #expect(await client.client.trackerAddresses(job.id) == [[a], [b]])

        #expect(try await client.client.setTrackers(job.id, [[c, " \(b) "], [], [c]]) == [[c, b]])
        await eventually { addresses(.stopped) == [a] && addresses(.started) == [a, b, c].sorted() }
        #expect(await client.client.trackerAddresses(job.id)?.joined().sorted() == [b, c].sorted())
        // For the queue to store.
        await eventually { log.lastState?.hasEditedTrackers == true }
        #expect(log.lastState?.trackers.joined().sorted() == [b, c].sorted())

        await #expect(throws: TrackerListError.notATracker("ftp://127.0.0.1/x")) { try await client.client.setTrackers(job.id, [["ftp://127.0.0.1/x"]]) }
        await #expect(throws: TrackerListError.tooMany) { try await client.client.setTrackers(job.id, [(0...100).map { "http://127.0.0.1/\($0)" }]) }
        await #expect(throws: TrackerListError.notActive) { try await client.client.setTrackers(UUID(), [[a]]) }

        // The next start uses the owner's list, not the one in the torrent file, and in its order.
        await client.client.pause(job.id)
        var again = job
        again.torrent = log.lastState
        try again.torrent?.setTrackers([[b, a, c]])
        for _ in 0..<5 {
            _ = client.client.start(again, resume: true)
            await eventually { await client.client.trackerAddresses(job.id) == [[b, a, c]] }
            await client.client.pause(job.id)
        }
        await client.client.shutDown()
    }

    @Test func T55_refusedForPrivateTorrents() async throws {
        let client = try TestClient(environment: { $0.tracker = FakeTracker { _, _ in none } })
        let own = [["http://127.0.0.1:1/announce"]]
        let (job, log) = try await client.seed(.single("private.bin", size: 100_000, trackers: own, isPrivate: true))
        await #expect(throws: TrackerListError.isPrivate) { try await client.client.setTrackers(job.id, [["http://127.0.0.1:2/announce"]]) }
        #expect(await client.client.trackerAddresses(job.id) == own)
        var state = try #require(log.lastState)
        #expect(throws: TrackerListError.isPrivate) { try state.setTrackers([]) }
        #expect(state.trackers == own && !state.hasEditedTrackers)
        await client.client.shutDown()
    }

    // MARK: What the file says

    @Test func commentCreatorAndDate() throws {
        let fixture = TorrentFixture.single("about.bin", size: 100_000)
        func state(_ fields: [String: Data]) throws -> TorrentState { try Metainfo(torrentFile: fixture.with(fields).metainfo).state() }
        let full = try state(["comment": TorrentFixture.text(" Line\nTwo\u{7} "), "created by": TorrentFixture.text("Maker 1"), "creation date": Data("i1700000000e".utf8)])
        #expect(full.comment == "Line\nTwo" && full.creator == "Maker 1" && full.creationDate == Date(timeIntervalSince1970: 1_700_000_000))
        let odd = try state(["comment": Data("i5e".utf8), "created by": TorrentFixture.text(""), "creation date": Data("i-5e".utf8)])
        #expect(odd.comment == nil && odd.creator == nil && odd.creationDate == nil)
        #expect(try state(["comment": TorrentFixture.text(String(repeating: "x", count: 100_000))]).comment?.count == 4_096)
        #expect(try state(["creation date": Data("i\(Int64.max)e".utf8)]).creationDate == nil)
    }

    @Test func ipv6AddressIsToldToHTTPTrackers() async throws {
        let tracker = FakeTracker { _, _ in none }
        let own = try #require(PeerAddress(host: "2001:db8::7", port: 1))
        let client = try TestClient(environment: { $0.tracker = tracker; $0.ipv6 = { own } })
        try await client.seed(.single("v6.bin", size: 100_000, trackers: [["http://127.0.0.1:1/announce"]]))
        await eventually { !tracker.all.isEmpty }
        let request = try #require(tracker.all.first?.request)
        #expect(HTTPTracker.url(request, "http://127.0.0.1:1/announce")?.query()?.hasSuffix("&ipv6=2001%3Adb8%3A%3A7") == true)
        await client.client.shutDown()
        // By itself a client that may reach only this Mac does not look for one.
        let plain = try TestClient(environment: { $0.tracker = tracker })
        try await plain.seed(.single("v4.bin", size: 100_000, trackers: [["http://127.0.0.1:1/announce"]]))
        await eventually { tracker.all.last?.request.ipv6 == nil }
        await plain.client.shutDown()
    }
}

struct CompletedAnnounceTests {
    /// Started and complete, with the `completed` announce handed out and not answered yet.
    private func completing() throws -> (TrackerSchedule, TrackerSchedule.Announce) {
        var schedule = TrackerSchedule([["http://a.test/announce"]])
        schedule.succeeded(try #require(schedule.due(.zero).first), none, now: .zero)
        schedule.downloadCompleted(.seconds(10))
        let announce = try #require(schedule.due(.seconds(10)).first)
        #expect(announce.event == .completed)
        return (schedule, announce)
    }

    /// Trackers count downloads by this event.
    @Test func stoppingWhileCompletedIsOnItsWayDoesNotRepeatIt() throws {
        var (schedule, _) = try completing()
        #expect(schedule.stop().map { $0.map(\.event) } == [[.stopped]])
    }

    @Test func completedThatFailedIsSaidAtTheEnd() throws {
        var (schedule, announce) = try completing()
        schedule.failed(announce, "x", now: .seconds(11))
        #expect(schedule.stop().map { $0.map(\.event) } == [[.completed, .stopped]])
    }

    @Test func completedThatFailedIsRepeatedOnce() throws {
        var (schedule, announce) = try completing()
        schedule.failed(announce, "x", now: .seconds(11))
        let again = try #require(schedule.due(.seconds(3_600)).first)
        #expect(again.event == .completed)
        schedule.succeeded(again, none, now: .seconds(3_600))
        #expect(schedule.stop().map { $0.map(\.event) } == [[.stopped]])
    }
}
