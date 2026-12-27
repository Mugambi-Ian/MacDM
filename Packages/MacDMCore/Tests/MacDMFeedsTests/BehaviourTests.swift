import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMFeeds

@Suite struct BehaviourTests {
    @Test func aFailedFirstFetchStoresNothingAndPreviewStoresNothing() async throws {
        let h = try await Harness.start()
        await #expect(throws: FeedError.httpStatus(404)) {
            try await h.controller.add(Feed(url: h.url("missing.xml")), downloadExisting: nil)
        }
        for address in ["file:///etc/passwd", "ftp://127.0.0.1/a", "magnet:?xt=urn:btih:0"] {
            await #expect(throws: FeedError.self) { try await h.controller.preview(URL(string: address)!) }
        }
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        let preview = try await h.controller.preview(h.url())
        #expect(preview.title == "Test Feed" && preview.items.count == 1)
        #expect(await h.settings.settings.feeds.isEmpty)
        #expect(h.queue.drafts.isEmpty)
    }

    @Test func errorsNameTheHostOnly() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        var feed = try await h.feed(id)
        feed.url = h.url("gone.xml", ["passkey": "s3cret-token"])
        await h.controller.update(feed)
        await h.controller.refresh(id)
        let error = try #require(try await h.feed(id).lastError)
        #expect(error.contains("127.0.0.1"))
        #expect(!error.contains("s3cret") && !error.contains("gone.xml"))
    }

    @Test func historySurvivesRelaunchAndIsBounded() async throws {
        var state = FeedState()
        let feed = UUID()
        for batch in 0..<30 {
            state.retain(current: (0..<500).map { FeedItem(id: "item-\(batch)-\($0)", feedID: feed, title: "t") })
        }
        #expect(state.items.count == 2_000)
        #expect(state.seen.count == 10_000)
        #expect(state.items.first?.id == "item-29-0")
        // The most recently dropped are the ones remembered.
        #expect(state.seen.contains(FeedRules.digest("item-25-499")))
        #expect(!state.seen.contains(FeedRules.digest("item-0-0")))

        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        let file = h.directory.paths.feedItemsFile(id)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func aDroppedItemIsNotDownloadedAgain() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        var state = FeedState()
        state.initialised = true
        state.seen = [FeedRules.digest("guid-1")]
        try FeedStore(paths: h.directory.paths).save(state, for: id)
        let (second, queue) = h.relaunched()
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        await second.refresh(id)
        #expect(queue.drafts.isEmpty)
        #expect(await second.items(id).map(\.state) == [.seen])
    }

    @Test func aDamagedStateFileDownloadsNothing() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        try Data("{ not json".utf8).write(to: h.directory.paths.feedItemsFile(id))
        let (second, queue) = h.relaunched()
        await second.refresh(id)
        // The whole document was asked for again, and taken as a first fetch.
        #expect(try h.requests().last?.headers["if-none-match"] == nil)
        #expect(queue.drafts.isEmpty)
        #expect(await second.items(id).map(\.state) == [.seen])
    }

    @Test func aFeedKeptInSettingsWithoutHistoryIsTakenAsNew() async throws {
        let h = try await Harness.start()
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        let feed = Feed(url: h.url(), autoDownload: true)
        try await h.settings.update { $0.feeds = [feed] }
        await h.startScheduler()
        #expect(try h.requests().count == 1)
        #expect(h.queue.drafts.isEmpty)
        #expect(try await h.feed(feed.id).title == "Test Feed")
        await h.controller.stop()
    }

    @Test func aPassingQueueFailureLeavesTheItemForTheOwner() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        h.queue.reject(with: JobError(code: "shuttingDown", message: "MacDM is quitting."))
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        await h.controller.refresh(id)
        #expect(await h.states(id)["guid-1"] == .new)
        h.queue.reject(with: JobError(code: "invalidDestination", message: "The destination folder is not valid."))
        _ = await h.controller.download("guid-1", in: id)
        #expect(await h.states(id)["guid-1"] == .skipped(reason: "The destination folder is not valid."))
    }

    @Test func anItemThatGainsAFileIsDownloaded() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        try h.write(Fixtures.rss(["<item><title>Soon</title><guid>guid-1</guid></item>"]))
        await h.controller.refresh(id)
        #expect(await h.states(id)["guid-1"] == .skipped(reason: "no downloadable file"))
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        await h.controller.refresh(id)
        #expect(h.queue.drafts.count == 1)
    }

    @Test func destinations() {
        var feed = Feed(url: URL(string: "http://example.invalid/f")!, title: "../../etc", subfolderPerFeed: false)
        #expect(FeedRules.destination(for: feed, downloadDirectory: "/d") == nil)
        feed.destinationDirectory = "/x"
        #expect(FeedRules.destination(for: feed, downloadDirectory: "/d") == "/x")
        feed.subfolderPerFeed = true
        #expect(FeedRules.destination(for: feed, downloadDirectory: "/d") == "/x/-..-etc")
        feed.destinationDirectory = nil
        feed.title = ".."
        #expect(FeedRules.destination(for: feed, downloadDirectory: "/d") == "/d/download")
        feed.title = ""
        #expect(FeedRules.destination(for: feed, downloadDirectory: "/d") == "/d/example.invalid")
    }

    @Test func signInInAnEnclosureAddressGoesToTheSecrets() {
        let feed = Feed(url: URL(string: "http://example.invalid/f")!)
        let item = FeedItem(id: "1", feedID: feed.id, title: "t")
        let draft = FeedRules.draft(for: Enclosure(url: URL(string: "http://me:pw@example.invalid/a")!),
                                    of: item, in: feed, destination: nil)
        #expect(draft.url.absoluteString == "http://example.invalid/a")
        #expect(draft.secrets.authorization == JobSecrets.basic(user: "me", password: "pw"))
    }

    @Test func theFeedEditorKeepsWhatTheFetchLearned() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        let stored = try await h.feed(id)
        var edited = Feed(id: id, url: stored.url, title: "Mine", intervalMinutes: 1)
        await h.controller.update(edited)
        var feed = try await h.feed(id)
        #expect(feed.title == "Mine" && feed.intervalMinutes == 5 && feed.etag == stored.etag)
        // The owner's title is never replaced by the feed's.
        try h.write(Fixtures.rss(title: "Renamed by the server", []))
        await h.controller.refresh(id)
        #expect(try await h.feed(id).title == "Mine")

        edited.url = h.url("other.xml")
        edited.intervalMinutes = 100_000
        await h.controller.update(edited)
        feed = try await h.feed(id)
        #expect(feed.etag == nil && feed.lastChecked == nil && feed.intervalMinutes == 1440)
    }

    @Test func removeDeletesTheFeedAndItsHistory() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([Fixtures.item(1)]))
        await h.startScheduler()
        await h.controller.remove(id)
        #expect(await h.settings.settings.feeds.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.directory.paths.feedItemsFile(id).path(percentEncoded: false)))
        await h.clock.advance(by: .seconds(3600))
        await h.settle()
        #expect(try h.requests().count == 1)
        await h.controller.stop()
    }

    @Test func eventsAreSent() async throws {
        let h = try await Harness.start()
        let events = await h.controller.events()
        let id = try await h.add(Fixtures.rss([]))
        await h.controller.stop()
        var seen: [FeedEvent] = []
        for await event in events { seen.append(event) }
        #expect(seen.contains(.itemsChanged(id)))
        #expect(seen.contains { if case .feedChanged(let feed) = $0 { feed.id == id } else { false } })
    }

    // MARK: Scheduling

    @Test(arguments: [
        NetworkState(satisfied: false), NetworkState(constrained: true),
    ])
    func checksWaitForAUsableNetwork(_ state: NetworkState) async throws {
        let h = try await Harness.start()
        try await h.settings.update { $0.pauseOnConstrainedNetwork = true }
        let id = try await h.add(Fixtures.rss([])) { $0.intervalMinutes = 5 }
        await h.startScheduler()
        h.system.send(state)
        await h.settle()
        for _ in 0..<50 { await Task.yield() }
        await h.advance(minutes: 60)
        #expect(try h.requests().count == 1)
        #expect(try await h.feed(id).lastError == nil)

        // Back: checked after the random delay, not at once.
        h.system.send(NetworkState())
        for _ in 0..<200 { await Task.yield() }
        #expect(try h.requests().count == 1)
        await h.clock.advance(by: .seconds(30))
        await h.settle()
        #expect(try h.requests().count == 2)
        await h.controller.stop()
    }

    @Test func theNetworkSettingsCountAsSoonAsTheyChange() async throws {
        let h = try await Harness.start()
        try await h.settings.update { $0.pauseOnConstrainedNetwork = true }
        try await h.add(Fixtures.rss([])) { $0.intervalMinutes = 5 }
        await h.startScheduler()
        h.system.send(NetworkState(constrained: true))
        for _ in 0..<200 { await Task.yield() }
        await h.advance(minutes: 60)
        #expect(try h.requests().count == 1)

        try await h.settings.update { $0.pauseOnConstrainedNetwork = false }
        await h.controller.settingsDidChange()
        await h.clock.advance(by: .seconds(30))
        await h.settle()
        #expect(try h.requests().count == 2)
        await h.controller.stop()
    }

    @Test func overdueFeedsAreSpreadOutAfterLaunchAndWake() async throws {
        let h = try await Harness.start(jitter: .seconds(45))
        try await h.add(Fixtures.rss([]))
        h.skew.seconds.withLock { $0 = 5 * 3600 }
        await h.startScheduler()
        await h.clock.advance(by: .seconds(44))
        await h.settle()
        #expect(try h.requests().count == 1)
        await h.clock.advance(by: .seconds(1))
        await h.settle()
        #expect(try h.requests().count == 2)

        h.skew.seconds.withLock { $0 += 5 * 3600 }
        h.system.send(.didWake)
        for _ in 0..<200 { await Task.yield() }
        await h.clock.advance(by: .seconds(45))
        await h.settle()
        #expect(try h.requests().count == 3)
        await h.controller.stop()
    }

    @Test func aFeedNotYetDueWaitsForTheRestOfItsInterval() async throws {
        let h = try await Harness.start()
        let id = try await h.add(Fixtures.rss([]))
        h.skew.seconds.withLock { $0 = 20 * 60 }
        await h.startScheduler()
        let next = try #require(await h.controller.nextCheck(id))
        #expect(next == Harness.epoch.addingTimeInterval(30 * 60))
        await h.advance(minutes: 9)
        #expect(try h.requests().count == 1)
        await h.advance(minutes: 1)
        #expect(try h.requests().count == 2)
        await h.controller.stop()
    }

    @Test func disabledFeedsAreNotChecked() async throws {
        let h = try await Harness.start()
        try await h.add(Fixtures.rss([])) { $0.enabled = false }
        await h.startScheduler()
        await h.advance(minutes: 90)
        #expect(try h.requests().count == 1)
        await h.controller.stop()
    }

    @Test func noMoreThanTwoChecksAtOnce() async throws {
        let h = try await Harness.start()
        let server = try await ScriptedServer.start { _ in .init(body: Fixtures.rss([]), held: true) }
        var ids: [Feed.ID] = []
        for number in 0..<6 {
            let feed = Feed(url: server.url.appending(path: "\(number)"))
            try await h.settings.update { $0.feeds.append(feed) }
            ids.append(feed.id)
        }
        let checks = ids.map { id in Task { await h.controller.refresh(id) } }
        let limit = ContinuousClock.now.advanced(by: .seconds(20))
        for answered in [0, 2, 4] {
            while server.heldCount < 2, ContinuousClock.now < limit { await Task.yield() }
            // Time for a third request to arrive, were one allowed out.
            for _ in 0..<2_000 { await Task.yield() }
            #expect(server.heldCount == 2)
            #expect(server.requests.count == answered + 2)
            server.release()
        }
        for check in checks { await check.value }
        #expect(server.requests.count == 6)
        // Every change to the shared feed list survived.
        #expect(await h.settings.settings.feeds.allSatisfy { $0.lastChecked != nil && $0.title == "Test Feed" })
    }

    // MARK: Fetching

    @Test func permanentRedirectsMoveTheFeedAndTemporaryOnesDoNot() async throws {
        let h = try await Harness.start()
        let server = try await ScriptedServer.start { path in
            switch path {
            case "/old": .init(status: 301, headers: ["Location": "/newer"])
            case "/newer": .init(status: 308, headers: ["Location": "/new"])
            case "/temp": .init(status: 302, headers: ["Location": "/new"])
            case "/mixed": .init(status: 302, headers: ["Location": "/old"])
            case "/loop": .init(status: 301, headers: ["Location": "/loop"])
            case "/file": .init(status: 301, headers: ["Location": "file:///etc/passwd"])
            default: .init(body: Fixtures.rss(["<item><guid>g</guid><enclosure url=\"rel.mp3\"/></item>"]))
            }
        }
        func added(_ path: String) async throws -> String {
            let feed = Feed(url: server.url.appending(path: path))
            try await h.controller.add(feed, downloadExisting: nil)
            return try await h.feed(feed.id).url.path()
        }
        #expect(try await added("old") == "/new")
        #expect(try await added("temp") == "/temp")
        #expect(try await added("mixed") == "/mixed")
        await #expect(throws: FeedError.self) { try await added("loop") }
        await #expect(throws: FeedError.self) { try await added("file") }
        #expect(server.requests.count { $0.hasPrefix("GET /loop") } <= 11)
    }

    @Test func aSignInIsNotSentToAnotherHost() async throws {
        let h = try await Harness.start()
        let elsewhere = try await ScriptedServer.start { _ in .init(body: Fixtures.rss([])) }
        let target = elsewhere.url.appending(path: "feed").absoluteString
        let server = try await ScriptedServer.start { _ in .init(status: 302, headers: ["Location": target]) }
        _ = try await h.controller.preview(URL(string: "http://me:pw@127.0.0.1:\(server.port)/feed")!)
        #expect(server.requests.first?.contains("Authorization: Basic") == true)
        #expect(server.requests.first?.contains("me:pw@") == false)
        #expect(elsewhere.requests.first?.contains("Authorization") == false)
    }

    @Test func aFeedOnTheInternetIsNotSentOnToThisMac() async throws {
        let h = try await Harness.start()
        try h.write(Fixtures.rss([Fixtures.item(1)]))
        let feed = Feed(url: RemoteStandIn.url("feed", ["to": h.url().absoluteString]))
        await #expect(throws: FeedError.self) { try await h.controller.add(feed, downloadExisting: nil) }
        await #expect(throws: FeedError.self) { try await h.controller.preview(feed.url) }
        #expect(try h.requests().isEmpty)
        // The owner may add the same address directly.
        try await h.controller.add(Feed(url: h.url()), downloadExisting: nil)
        #expect(try h.requests().count == 1)
    }

    @Test func filesNearerThanTheFeedAreNotQueued() async throws {
        let h = try await Harness.start()
        let near = ["http://127.0.0.1:9/a.mp3", "http://nas.local/b.torrent", "http://192.168.1.1/reboot"]
        let items = near.enumerated().map { Fixtures.item($0 + 1, url: $1) } + [Fixtures.item(4)]
        let feed = Feed(url: RemoteStandIn.url("feed", ["body": Fixtures.rss(items)]), autoDownload: true)
        try await h.controller.add(feed, downloadExisting: 10)
        #expect(h.queue.urls == ["http://example.invalid/files/episode4.mp3"])
        let states = await h.states(feed.id)
        #expect(states.values.count { if case .skipped = $0 { true } else { false } } == 3)

        // Nor with the Download button: the list does not show where a file is.
        let refused = try #require(await h.controller.items(feed.id).first { if case .skipped = $0.state { true } else { false } })
        let outcomes = await h.controller.download(refused.id, in: feed.id)
        #expect(outcomes.count == 1 && h.queue.drafts.count == 1)

        // A feed on this Mac may point here.
        try await h.add(Fixtures.rss(items), downloadExisting: 10)
        #expect(h.queue.urls.count == 5)
    }

    @Test func requestSettings() {
        let request = FeedFetcher.request(URL(string: "http://127.0.0.1/f")!, etag: nil, lastModified: nil,
                                          userAgent: "agent", authorization: nil)
        #expect(request.timeoutInterval == 20)
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "agent")
        #expect(FeedFetcher.proxyDictionary("", bypass: []) == nil)
        #expect(FeedFetcher.proxyDictionary("socks5://127.0.0.1:9", bypass: [])?["SOCKSPort"] as? Int == 9)
        #expect(FeedFetcher.proxyDictionary("http://127.0.0.1:8", bypass: ["a"])?["HTTPSPort"] as? Int == 8)
        #expect(FeedFetcher.proxyDictionary("junk://x", bypass: []) == nil)
    }

    @Test func aProxySettingThatIsNoProxyLetsNothingThrough() async throws {
        let server = try await RangeServer.start()
        for proxy in ["127.0.0.1:8080", "junk://x"] {
            await #expect(throws: FeedError.network(code: URLError.cannotConnectToHost.rawValue)) {
                try await FeedFetcher().fetch(server.url("f.xml", size: 10), etag: nil, lastModified: nil, userAgent: "x", proxy: proxy, proxyBypass: [])
            }
        }
        #expect(try server.requests().isEmpty)
    }
}

/// A field that a later version adds is missing in the files of this one. That must not lose the
/// history, or old items would look new.
@Test func aFileWithoutAFieldKeepsTheHistory() throws {
    let temporary = try TemporaryDirectory()
    let store = FeedStore(paths: temporary.paths)
    let id = UUID()
    var state = FeedState()
    state.initialised = true
    state.failures = 2
    state.items = [FeedItem(id: "a", feedID: id, title: "A", state: .seen)]
    state.seen = ["digest"]
    try store.save(state, for: id)
    let file = temporary.paths.feedItemsFile(id)
    let whole = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(whole.count == 5)
    for key in whole.keys {
        var fields = whole
        fields[key] = nil
        try JSONSerialization.data(withJSONObject: fields).write(to: file)
        let loaded = store.load(id)
        if key != "seen" { #expect(loaded.seen == state.seen, "without \(key)") }
        if key != "items" { #expect(loaded.items == state.items, "without \(key)") }
        // Items in the file prove that the feed was fetched.
        #expect(loaded.initialised, "without \(key)")
    }
}
