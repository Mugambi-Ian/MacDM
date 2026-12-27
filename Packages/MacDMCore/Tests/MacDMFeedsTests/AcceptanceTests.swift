import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMFeeds

@Suite struct FeedAcceptanceTests {
    @Test func F1_rss2WithEnclosures() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(2, length: 4321), Fixtures.item(1)]))
        let items = await h.controller.items(id)
        #expect(items.map(\.id) == ["guid-2", "guid-1"])
        #expect(items[0].title == "Episode 2")
        #expect(items[0].published == MacDMJSON.date(from: "2026-01-01T12:02:00Z"))
        #expect(items[0].enclosures == [Enclosure(url: URL(string: "http://example.invalid/files/episode2.mp3")!,
                                                  length: 4321, type: "audio/mpeg")])
        #expect(items[0].link == URL(string: "http://example.invalid/pages/2"))
        #expect(try await h.feed(id).title == "Test Feed")
    }

    @Test func F2_atomEnclosureLinks() throws {
        let parsed = try FeedParser.parse(Data(Fixtures.atom.utf8), feedID: UUID(), baseURL: Fixtures.base)
        #expect(parsed.title == "Releases")
        #expect(parsed.items.map(\.id) == ["urn:release:2", "urn:release:1"])
        #expect(parsed.items[0].title == "Version 2")
        #expect(parsed.items[0].published == MacDMJSON.date(from: "2026-03-02T08:00:00Z"))
        #expect(parsed.items[0].link == URL(string: "http://example.invalid/releases/notes/2"))
        #expect(parsed.items[0].enclosures.first?.url.absoluteString == "http://example.invalid/releases/app-2.dmg")
        #expect(parsed.items[0].enclosures.first?.length == 2048)
        #expect(parsed.items[1].published == MacDMJSON.date(from: "2026-02-01T09:30:00.250Z"))
        #expect(parsed.items[1].enclosures.first?.url.absoluteString == "http://example.invalid/old/app-1.dmg")
    }

    @Test func F3_mediaRSSContent() throws {
        let parsed = try FeedParser.parse(Data(Fixtures.mediaRSS.utf8), feedID: UUID(), baseURL: Fixtures.base)
        #expect(parsed.items.map { $0.enclosures.map(\.url.lastPathComponent) } == [["one.mp4"], ["two-high.mp4"]])
        #expect(parsed.items[0].enclosures[0].length == 5000)
        #expect(parsed.items[1].enclosures[0].type == "video/mp4")
    }

    @Test func F4_hostileDocumentsStoreAnErrorAndFetchNothingElse() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        try h.write("secret", to: "secret.txt")
        let secret = h.url("secret.txt").absoluteString

        let hostile = [
            "<rss><channel><item><title>broken",
            "<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY x SYSTEM \"\(secret)\">]><rss><channel><title>&x;</title></channel></rss>",
            "<!DOCTYPE rss [<!ENTITY % p SYSTEM \"\(secret)\"> %p;]><rss><channel/></rss>",
            "<!DOCTYPE rss [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;\">]><rss><channel><title>&b;</title></channel></rss>",
            "<html><body><p>Sign in<br></body></html>",
        ]
        for document in hostile {
            try h.write(document)
            await h.controller.refresh(id)
            #expect(try await h.feed(id).lastError != nil, "\(document.prefix(60))")
            #expect(await h.controller.items(id).count == 1)
        }
        // An external DTD is dropped without being read, and the feed still works.
        try h.write("<!DOCTYPE rss SYSTEM \"\(secret)\">" + "<rss><channel><title>ok</title></channel></rss>")
        await h.controller.refresh(id)
        #expect(try await h.feed(id).lastError == nil)
        #expect(try h.requests("secret.txt").isEmpty)
        #expect(h.queue.drafts.isEmpty)
    }

    @Test(arguments: [[:], ["chunked": "1"]])
    func F4_bodyOverTenMegabytesIsRefused(_ options: [String: String]) async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        var feed = try await h.feed(id)
        feed.url = h.server.url("big.xml", size: 11 << 20, options)
        await h.controller.update(feed)
        await h.controller.refresh(id)
        #expect(try await h.feed(id).lastError?.contains("larger than 10 MB") == true)
    }

    @Test func F5_firstFetchQueuesNothing() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(2), Fixtures.item(1)]))
        #expect(h.queue.drafts.isEmpty)
        #expect(await h.states(id) == ["guid-2": .seen, "guid-1": .seen])
    }

    @Test func F5_downloadExistingQueuesTheNewestOnly() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss((1...5).reversed().map { Fixtures.item($0) }), downloadExisting: 3) {
            $0.autoDownload = false
        }
        #expect(h.queue.urls.map { $0.suffix(12) } == ["episode3.mp3", "episode4.mp3", "episode5.mp3"])
        let states = await h.states(id)
        #expect(states["guid-1"] == .seen && states["guid-2"] == .seen)
        #expect(states["guid-5"]?.isQueued == true)
    }

    @Test func F6_newItemBecomesExactlyOneJob() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss(title: "My: Show", [Fixtures.item(1)])) { $0.startPaused = true }
        try h.write(Fixtures.rss(title: "My: Show", [Fixtures.item(2), Fixtures.item(1)]))
        await h.controller.refresh(id)

        let draft = try #require(h.queue.drafts.first)
        #expect(h.queue.drafts.count == 1)
        #expect(draft.origin == .feed(id: id, itemGUID: "guid-2"))
        #expect(draft.url.absoluteString == "http://example.invalid/files/episode2.mp3")
        #expect(draft.request.referer?.absoluteString == "http://example.invalid/pages/2")
        #expect(draft.startPaused)
        #expect(draft.category == nil)
        #expect(draft.expectedSize == 1000)
        let folder = h.directory.paths.defaultDownloadDirectory.appending(path: "My- Show").path(percentEncoded: false)
        #expect(draft.destinationDirectory == folder)
        #expect(FileManager.default.fileExists(atPath: folder))
        #expect(await h.states(id)["guid-2"]?.isQueued == true)
    }

    @Test func F6_withoutAutoDownloadItemsWaitForTheOwner() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)])) { $0.autoDownload = false }
        try h.write(Fixtures.rss([Fixtures.item(2), Fixtures.item(1)]))
        await h.controller.refresh(id)
        #expect(h.queue.drafts.isEmpty)
        #expect(await h.states(id)["guid-2"] == .new)

        let outcomes = await h.controller.download("guid-2", in: id)
        #expect(outcomes.count == 1 && outcomes[0].addedID != nil)
        #expect(await h.states(id)["guid-2"] == .queued(jobID: try #require(outcomes[0].addedID)))
        #expect(await h.controller.download("no such item", in: id).isEmpty)

        try h.write(Fixtures.rss([Fixtures.item(3), Fixtures.item(2), Fixtures.item(1)]))
        await h.controller.refresh(id)
        await h.controller.markAllSeen(id)
        #expect(await h.states(id)["guid-3"] == .seen)
    }

    @Test func F7_sameGuidWithANewAddressIsNotQueuedAgain() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        try h.write(Fixtures.rss([Fixtures.item(2), Fixtures.item(1)]))
        await h.controller.refresh(id)
        try h.write(Fixtures.rss([Fixtures.item(2, url: "http://example.invalid/new/episode2.mp3"), Fixtures.item(1)]))
        await h.controller.refresh(id)
        #expect(h.queue.drafts.count == 1)
        // The stored item follows the new address, so that "Download" uses it.
        let item = try #require(await h.controller.items(id).first { $0.id == "guid-2" })
        #expect(item.enclosures[0].url.path() == "/new/episode2.mp3")
        #expect(item.state.isQueued)

        // Nor after a relaunch, nor after it left the feed and came back.
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        await h.controller.refresh(id)
        let (second, queue) = h.relaunched()
        try h.write(Fixtures.rss([Fixtures.item(2), Fixtures.item(1)]))
        await second.refresh(id)
        #expect(queue.drafts.isEmpty)
        #expect(await second.items(id).count == 2)
    }

    struct FilterCase: Sendable, CustomTestStringConvertible {
        var include: [String] = []
        var exclude: [String] = []
        var minimum: Int64?
        var maximum: Int64?
        var expected: [String]
        var testDescription: String { "+\(include) -\(exclude) \(minimum ?? -1)...\(maximum ?? -1)" }
    }

    @Test(arguments: [
        FilterCase(expected: ["linux", "Linux beta", "windows", "unsized"]),
        FilterCase(include: ["LINUX"], expected: ["linux", "Linux beta"]),
        FilterCase(include: ["linux", "windows"], exclude: ["beta"], expected: ["linux", "windows"]),
        FilterCase(include: ["/^win.*s$/"], expected: ["windows"]),
        FilterCase(exclude: ["/BETA$/", "uns"], expected: ["linux", "windows"]),
        FilterCase(include: ["  "], exclude: [""], expected: ["linux", "Linux beta", "windows", "unsized"]),
        FilterCase(include: ["/(/"], expected: []),
        FilterCase(exclude: ["/(/"], expected: []),
        FilterCase(minimum: 200, expected: ["Linux beta", "windows", "unsized"]),
        FilterCase(maximum: 200, expected: ["linux", "Linux beta", "unsized"]),
        FilterCase(minimum: 150, maximum: 250, expected: ["Linux beta", "unsized"]),
    ])
    func F8_filters(_ test: FilterCase) async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([])) {
            $0.include = test.include
            $0.exclude = test.exclude
            $0.minimumSize = test.minimum
            $0.maximumSize = test.maximum
        }
        try h.write(Fixtures.rss([
            Fixtures.item(4, title: "unsized", length: nil), Fixtures.item(3, title: "windows", length: 300),
            Fixtures.item(2, title: "Linux beta", length: 200), Fixtures.item(1, title: "linux", length: 100),
        ]))
        await h.controller.refresh(id)
        let titles = Dictionary(uniqueKeysWithValues: (await h.controller.items(id)).map { ($0.id, $0.title) })
        let queued = h.queue.drafts.compactMap { draft -> String? in
            if case .feed(_, let guid) = draft.origin { titles[guid] } else { nil }
        }
        #expect(queued == test.expected)
        for item in await h.controller.items(id) where !test.expected.contains(item.title) {
            if case .skipped(let reason) = item.state { #expect(!reason.isEmpty) } else { Issue.record("\(item.title) not skipped") }
        }
    }

    @Test func F9_conditionalRequestAndNoReparseOn304() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        let stored = try await h.feed(id)
        let etag = try #require(stored.etag)
        let modified = try #require(stored.lastModified)
        let items = await h.controller.items(id)

        h.skew.seconds.withLock { $0 = 100 }
        await h.controller.refresh(id)
        let request = try #require(try h.requests().last)
        #expect(request.status == 304)
        #expect(request.headers["if-none-match"] == etag)
        #expect(request.headers["if-modified-since"] == modified)
        #expect(request.headers["user-agent"] == "MacDM/1.0 (Macintosh)")
        #expect(request.headers["accept"] == FeedFetcher.accept)
        let after = try await h.feed(id)
        #expect(after.lastChecked == stored.lastChecked?.addingTimeInterval(100))
        #expect(after.etag == etag && after.lastError == nil)
        #expect(await h.controller.items(id) == items)
    }

    @Test func F10_backOffDoublesAndSuccessResets() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)])) { $0.intervalMinutes = 5 }
        await h.startScheduler()
        try h.unpublish()

        // Due at 5, 15 (5 + 10), and 35 (15 + 20).
        var seen: [Int] = []
        var minute = 0
        for stop in [4, 5, 14, 15, 34, 35] {
            await h.advance(minutes: stop - minute)
            minute = stop
            seen.append(try h.requests().count - 1)
        }
        #expect(seen == [0, 1, 1, 2, 2, 3])
        #expect(try await h.feed(id).lastError == "127.0.0.1 answered with status 404.")

        // The next is at 75; it succeeds, and the interval is 5 minutes again.
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        await h.advance(minutes: 40)
        #expect(try h.requests().count == 5)
        #expect(try await h.feed(id).lastError == nil)
        await h.advance(minutes: 5)
        #expect(try h.requests().count == 6)
        await h.controller.stop()
    }

    @Test func F10_backOffStopsAtOneDayAndGoneDisables() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([])) { $0.intervalMinutes = 1000 }
        await h.startScheduler()
        try h.unpublish()
        await h.clock.advance(by: .seconds(1000 * 60))
        await h.settle()
        #expect(try h.requests().count == 2)
        // 2000 minutes would be next; the cap is 1440.
        await h.clock.advance(by: .seconds(1440 * 60 - 1))
        await h.settle()
        #expect(try h.requests().count == 2)
        await h.clock.advance(by: .seconds(1))
        await h.settle()
        #expect(try h.requests().count == 3)

        var feed = try await h.feed(id)
        feed.url = h.url("feed.xml", ["status": "410"])
        await h.controller.update(feed)
        await h.controller.refresh(id)
        let gone = try await h.feed(id)
        #expect(!gone.enabled)
        #expect(gone.lastError?.contains("gone") == true)
        #expect(await h.controller.nextCheck(id) == nil)
        await h.controller.stop()
    }

    @Test func F11_torrentEnclosureAndMagnetLinkWithoutATorrentModule() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        try h.write(Fixtures.torrents)
        await h.controller.refresh(id)

        #expect(h.queue.drafts.count == 3)
        #expect(h.queue.drafts.allSatisfy { $0.mimeType == "application/x-bittorrent" && $0.kind == .torrent })
        #expect(h.queue.urls.contains("http://example.invalid/t/one.torrent"))
        #expect(h.queue.urls.contains(Fixtures.magnetAddress))
        let states = await h.states(id)
        #expect(states["guid-1"]?.isQueued == true)
        #expect(states["m1"] == .skipped(reason: "torrent not supported"))
        #expect(states["m2"] == .skipped(reason: "torrent not supported"))

        // Remembered: not offered to the queue again.
        await h.controller.refresh(id)
        try h.write(Fixtures.torrents + " ")
        await h.controller.refresh(id)
        #expect(h.queue.drafts.count == 3)
    }

    @Test func F11_torrentDraftsAreQueuedWhenTheQueueTakesThem() async throws {
        let h = try await Harness.start(queue: FakeQueue(acceptsMagnets: true))
        let id = try await h.add(Fixtures.rss([])) { $0.exclude = ["link only"] }
        try h.write(Fixtures.torrents)
        await h.controller.refresh(id)
        #expect(h.queue.urls.count == 2)
        #expect(await h.states(id)["m1"]?.isQueued == true)
        #expect(await h.states(id)["m2"] == .skipped(reason: "matches an exclude filter"))
    }

    @Test func F12_keepLatestQueuesTheNewestTwo() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([])) { $0.keepLatest = 2 }
        try h.write(Fixtures.rss([3, 5, 1, 4, 2].map { Fixtures.item($0) }))
        await h.controller.refresh(id)
        #expect(h.queue.urls.map { $0.suffix(12) } == ["episode4.mp3", "episode5.mp3"])
        let states = await h.states(id)
        #expect(states["guid-4"]?.isQueued == true && states["guid-5"]?.isQueued == true)
        #expect([1, 2, 3].allSatisfy { states["guid-\($0)"] == .seen })
    }

    @Test func F13_intervalsOfFiveAndThirtyMinutesOverTwoHours() async throws {
        let h = try await Harness.start()
        try await h.add(Fixtures.rss([Fixtures.item(1)]), name: "fast.xml") { $0.intervalMinutes = 5 }
        try await h.add(Fixtures.rss([Fixtures.item(2)]), name: "slow.xml") { $0.intervalMinutes = 30 }
        await h.startScheduler()
        await h.advance(minutes: 120)
        // One fetch when added, then one per interval.
        #expect(try h.requests("fast.xml").count == 1 + 24)
        #expect(try h.requests("slow.xml").count == 1 + 4)
        await h.controller.stop()
        await h.clock.advance(by: .seconds(3600))
        #expect(try h.requests("fast.xml").count == 25)
    }
}
