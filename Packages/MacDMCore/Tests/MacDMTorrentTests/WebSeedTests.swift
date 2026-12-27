import Foundation
import MacDMEngine
import MacDMModels
import MacDMQueue
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

/// The real adapter over an engine that can only reach this Mac.
private func engineWebSeeds() -> EngineWebSeeds {
    let sessions = SessionFactory { configuration, delegate, queue in
        LoopbackGuard.install(in: configuration)
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }
    return EngineWebSeeds(engine: DownloadEngine(environment: EngineEnvironment(
        resumeStore: MemoryResumeStore(), secrets: MemorySecretStore(), hostProfiles: MemoryHostProfileStore(),
        settings: { EngineSettings(Settings()) }, sessionFactory: sessions)))
}

/// Serves a fixture from memory and counts.
private final class FakeWebSeeds: WebSeedFetching {
    struct Counts { var open = 0, most = 0, requests = 0, closed = 0, made = 0; var ranges: [Range<Int64>] = [] }
    let counts = Mutex(Counts())
    private let answer: @Sendable (URL, Range<Int64>, Int) async throws(WebSeedFailure) -> WebSeedReply

    init(_ answer: @escaping @Sendable (URL, Range<Int64>, _ request: Int) async throws(WebSeedFailure) -> WebSeedReply) { self.answer = answer }

    private struct Connection: WebSeedConnection {
        let owner: FakeWebSeeds
        func fetch(_ url: URL, range: Range<Int64>) async throws(WebSeedFailure) -> WebSeedReply {
            let number = owner.counts.withLock { counts in
                counts.open += 1
                counts.most = max(counts.most, counts.open)
                counts.requests += 1
                counts.ranges.append(range)
                return counts.requests
            }
            defer { owner.counts.withLock { $0.open -= 1 } }
            return try await owner.answer(url, range, number)
        }
        func close() { owner.counts.withLock { $0.closed += 1 } }
    }

    func makeConnection() -> any WebSeedConnection {
        counts.withLock { $0.made += 1 }
        return Connection(owner: self)
    }
}

private func reply(_ fixture: TorrentFixture, _ url: URL, _ range: Range<Int64>) -> WebSeedReply {
    WebSeedReply(data: fixture.data(offset: range.lowerBound, length: range.count), total: fixture.totalLength, url: url)
}

/// For refusals on purpose: `LoopbackGuard` keeps a record of them, which is for mistakes.
private let onlyHere = NetworkPolicy.loopback(allowsHost: { ["127.0.0.1", "::1"].contains($0) })

@Suite(.serialized) struct WebSeedTests {
    private static let mixed: [TorrentFixture.File] = [
        .init(["one & two.bin"], size: 700_001, seed: 1), .init(["Übung 100%", "what?#.bin"], size: 900_003, seed: 2), .init(["empty"], size: 0),
        .init(["last.bin"], size: 2 * mebibyte + 3, seed: 3),
    ]

    private func client(_ fetcher: (any WebSeedFetching)? = nil, ports: @escaping @Sendable () -> [UInt16] = { [] }) throws -> TestClient {
        try TestClient { _ in } environment: {
            $0.webSeeds = fetcher ?? engineWebSeeds()
            $0.tracker = FakeTracker.peers(ports)
            $0.network = onlyHere
        }
    }

    @discardableResult
    private func download(_ fixture: TorrentFixture, _ client: TestClient, _ change: (inout Job) -> Void = { _ in }) async throws -> TorrentProgress? {
        let job = try await client.job(fixture, change)
        let session: TorrentSession
        let log = EventLog(client.client.start(job, resume: false))
        session = try #require(client.client.session(job.id))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        let snapshot = await session.snapshot()
        await client.client.shutDown()
        return snapshot
    }

    // MARK: T46

    @Test func T46_singleFileFromAWebSeedAlone() async throws {
        let server = try await RangeServer.start()
        let fixture = TorrentFixture.single("only web.bin", size: 9 * mebibyte + 77, seed: 5)
            .with(["url-list": TorrentFixture.list([server.url("other name.bin", size: 9 * mebibyte + 77, seed: 5).absoluteString])])
        let progress = try #require(await download(fixture, client()))
        #expect(progress.peersConnected == 0 && progress.webSeeds.map(\.host) == ["127.0.0.1"])
        #expect(progress.webSeeds.first?.downloadedBytes == fixture.totalLength)
        let requests = try server.requests()
        #expect(!requests.isEmpty && requests.allSatisfy { $0.range != nil && $0.status == 206 && $0.headers["cookie"] == nil && $0.headers["authorization"] == nil })
        // Nothing twice.
        #expect(requests.reduce(0) { $0 + ($1.last ?? 0) - ($1.first ?? 0) + 1 } == fixture.totalLength)
    }

    enum Kind: CaseIterable { case v1, v1Padded, v2, hybrid }

    @Test(arguments: Kind.allCases) func T46_multipleFiles(_ kind: Kind) async throws {
        let server = try await RangeServer.start()
        var fixture = switch kind {
        case .v1: TorrentFixture.multiple("a b", Self.mixed)
        case .v1Padded: TorrentFixture.multiple("a b", [Self.mixed[0], .init([".pad", "x"], size: 86_431, isPadding: true), Self.mixed[1]])
        case .v2: TorrentFixture.version2("a b", Self.mixed)
        case .hybrid: TorrentFixture.version2("a b", Self.mixed, .hybrid)
        }
        try fixture.write(to: server.staticDirectory)
        // One value instead of a list is allowed too. Without the slash at the end one is added.
        fixture = fixture.with(["url-list": TorrentFixture.text(server.staticURL("").absoluteString.trimmingSuffix("/"))])
        try await download(fixture, client())
        let paths = Set(try server.requests().map(\.path))
        #expect(paths.count == fixture.files.count { !$0.isPadding && $0.content.size > 0 })
    }

    @Test(arguments: [false, true]) func T46_version2SingleFile(isHybrid: Bool) async throws {
        let server = try await RangeServer.start()
        let fixture = TorrentFixture.version2("one.bin", [.init(["one.bin"], size: 3 * mebibyte + 1, seed: 8)], isHybrid ? .hybrid : .v2)
        try fixture.write(to: server.staticDirectory)
        try await download(fixture.with(["url-list": TorrentFixture.text(server.staticURL("").absoluteString)]), client())
    }

    @Test func anUnwantedFileIsNotFetched() async throws {
        let server = try await RangeServer.start()
        let fixture = TorrentFixture.version2("v2", [.init(["a"], size: mebibyte, seed: 1), .init(["b"], size: mebibyte, seed: 2)])
        try fixture.write(to: server.staticDirectory)
        let client = try client()
        let job = try await client.job(fixture.with(["url-list": TorrentFixture.text(server.staticURL("").absoluteString)])) { $0.torrent?.files[0].wanted = false }
        let log = EventLog(client.client.start(job, resume: false))
        await log.finish()
        #expect(try server.requests().allSatisfy { $0.path.hasSuffix("/b") })
        await client.client.shutDown()
    }

    @Test func magnetLinksNameWebSeedsToo() async throws {
        let server = try await RangeServer.start()
        let fixture = TorrentFixture.single("m.bin", size: 2 * mebibyte, seed: 3)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let seed = server.url("m.bin", size: 2 * mebibyte, seed: 3).absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let client = try client { [port] }
        let preview = try await client.client.inspect(.magnet("magnet:?xt=urn:btih:\(fixture.infoHashHex)&ws=\(seed)&tr=http%3A%2F%2F127.0.0.1%3A9%2Fa"))
        var state = preview.state
        state.seedPolicy = .stopWhenComplete
        var job = Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
                      destinationDirectory: client.downloads.path(percentEncoded: false), status: .running, torrent: state)
        // Or the peer might be done before the web seed gets a turn.
        job.speedLimit = 1 << 20
        let log = EventLog(client.client.start(job, resume: false))
        await log.finish()
        #expect(try !server.requests().isEmpty)
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    // MARK: T47 and servers that do not behave

    @Test(arguments: [Kind.v1, .v2, .hybrid]) func T47_wrongBytes(_ kind: Kind) async throws {
        let server = try await RangeServer.start()
        let size = 8 * mebibyte
        let base = kind == .v1 ? TorrentFixture.single("t47.bin", size: size, seed: 4)
            : TorrentFixture.version2("t47.bin", [.init(["t47.bin"], size: size, seed: 4)], kind == .v2 ? .v2 : .hybrid)
        let fixture = base.with(["url-list": TorrentFixture.text(server.url("t47.bin", size: size, seed: 4, ["corrupt": "1"]).absoluteString)])
        let client = try client()
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        let session = try #require(client.client.session(job.id))
        // Alone with it, nothing is ever accepted.
        await eventually { await session.snapshot().webSeeds.first?.status == .dropped("It sent wrong data.") }
        #expect(await session.snapshot().downloadedBytes == 0)
        #expect(await session.strikesOfWebSeeds == [3])
        #expect(await session.banned.isEmpty)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: try #require(seeder.client.portStatus.listening))!], .tracker)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test(arguments: [["norange": "1"], ["full200": "1"], ["badrange": "1"], ["status": "404"], ["status": "403"], ["chunked": "1"], ["size": "999999"], ["size": "3145729"]])
    func aServerThatCannotBeUsedIsDropped(_ options: [String: String]) async throws {
        let server = try await RangeServer.start()
        let size = 3 * mebibyte
        let fixture = TorrentFixture.single("x.bin", size: size, seed: 6)
            .with(["url-list": TorrentFixture.text(server.url("x.bin", size: size, seed: 6, options).absoluteString)])
        let client = try client()
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        let session = try #require(client.client.session(job.id))
        await eventually { if case .dropped? = await session.snapshot().webSeeds.first?.status { true } else { false } }
        #expect(await session.snapshot().downloadedBytes == 0)
        let count = try server.requests().count
        #expect(count <= 2)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: try #require(seeder.client.portStatus.listening))!], .tracker)
        await log.finish()
        #expect(try server.requests().count == count)
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test(arguments: [["redirect": "signed"], ["failfirst": "1"], ["maxconns": "1"]]) func aDifficultServerIsStillUsed(_ options: [String: String]) async throws {
        let server = try await RangeServer.start()
        let size = 3 * mebibyte
        let fixture = TorrentFixture.single("x.bin", size: size, seed: 6)
            .with(["url-list": TorrentFixture.text(server.url("x.bin", size: size, seed: 6, options).absoluteString)])
        try await download(fixture, client())
    }

    // MARK: Rules, with a server in memory

    @Test func atMostFourConnections() async throws {
        let fixture = TorrentFixture.single("c.bin", size: 12 * mebibyte).with(["url-list": TorrentFixture.text("http://127.0.0.1:9/c.bin")])
        let fake = FakeWebSeeds { url, range, _ throws(WebSeedFailure) in
            try? await Task.sleep(for: .milliseconds(20))
            return reply(fixture, url, range)
        }
        try await download(fixture, client(fake))
        fake.counts.withLock {
            #expect($0.most == 4 && $0.closed == $0.made)
            // Whole pieces.
            #expect($0.ranges.allSatisfy { $0.lowerBound % (256 * 1024) == 0 && $0.count == 256 * 1024 })
        }
    }

    @Test func aBusyServerGetsFewerConnections() async throws {
        let fixture = TorrentFixture.single("c.bin", size: 6 * mebibyte).with(["url-list": TorrentFixture.text("http://127.0.0.1:9/c.bin")])
        let open = Mutex(0)
        let fake = FakeWebSeeds { url, range, _ throws(WebSeedFailure) in
            let isTooMany = open.withLock { value in
                value += 1
                return value > 2
            }
            defer { open.withLock { $0 -= 1 } }
            if isTooMany { throw .busy(retryAfter: .seconds(3600)) }
            try? await Task.sleep(for: .milliseconds(10))
            return reply(fixture, url, range)
        }
        let progress = try await download(fixture, client(fake))
        #expect(progress?.webSeeds.first?.downloadedBytes == fixture.totalLength)
        #expect(fake.counts.withLock { $0.requests } <= 24 + 2)
    }

    @Test func aRedirectToAForbiddenPlaceIsNotUsed() async throws {
        let fixture = TorrentFixture.single("c.bin", size: mebibyte).with(["url-list": TorrentFixture.text("http://127.0.0.1:9/c.bin")])
        let fake = FakeWebSeeds { _, range, _ throws(WebSeedFailure) in reply(fixture, URL(string: "http://elsewhere.invalid/c.bin")!, range) }
        let client = try client(fake)
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        let session = try #require(client.client.session(job.id))
        await eventually { if case .dropped? = await session.snapshot().webSeeds.first?.status { true } else { false } }
        #expect(await session.snapshot().downloadedBytes == 0 && log.failure == nil)
        await client.client.shutDown()
    }

    @Test func itsBytesCountAgainstTheSpeedLimit() async throws {
        let fixture = TorrentFixture.single("c.bin", size: 2 * mebibyte).with(["url-list": TorrentFixture.text("http://127.0.0.1:9/c.bin")])
        let fake = FakeWebSeeds { url, range, _ throws(WebSeedFailure) in reply(fixture, url, range) }
        let start = ContinuousClock.now
        try await download(fixture, client(fake)) { $0.speedLimit = 1 << 20 }
        // Two seconds, less a quarter of a second of burst.
        #expect(ContinuousClock.now - start >= .milliseconds(1700))
        #expect(fake.counts.withLock { $0.ranges.allSatisfy { $0.count <= 64 * 1024 } })
    }

    @Test func pausingEndsItsRequests() async throws {
        let fixture = TorrentFixture.single("c.bin", size: 2 * mebibyte).with(["url-list": TorrentFixture.text("http://127.0.0.1:9/c.bin")])
        let fake = FakeWebSeeds { _, _, _ throws(WebSeedFailure) in
            try? await Task.sleep(for: .seconds(3600))
            throw .stopped
        }
        let client = try client(fake)
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        await eventually { fake.counts.withLock { $0.open } == 1 }
        await client.client.pause(job.id)
        await eventually { fake.counts.withLock { $0.open == 0 && $0.closed == $0.made } }
        await eventually { log.paused != nil }
        #expect(log.paused != nil)
        await client.client.shutDown()
    }

    @Test func addressesUseTheNamesOfTheTorrent() throws {
        func torrent(_ info: String) throws -> Metainfo {
            var data = Data("d4:info".utf8)
            for character in info.unicodeScalars { data.append(UInt8(character.value)) }
            return try Metainfo(torrentFile: data + Data("e".utf8))
        }
        let hash = String(repeating: "x", count: 20)
        // The name has a byte that is not UTF-8; `a:b` cannot be a file name in MacDM.
        let multiple = try #require(WebSeedAddresses(torrent("d5:filesld6:lengthi5e4:pathl3:d e3:a:beed4:attr1:p6:lengthi3e4:pathl4:.pad1:3eed6:lengthi0e4:pathl1:zee"
            + "e4:name4:caf\u{E9}12:piece lengthi16384e6:pieces20:\(hash)e")))
        #expect(multiple.url("http://h/x", file: 0)?.absoluteString == "http://h/x/caf%E9/d%20e/a%3Ab")
        #expect(multiple.url("http://h/x/#part", file: 2)?.absoluteString == "http://h/x/caf%E9/z")
        #expect(multiple.url("http://h/x", file: 1) == nil && multiple.url("http://h/x", file: 3) == nil)
        let single = try #require(WebSeedAddresses(torrent("d6:lengthi5e4:name3:a b12:piece lengthi16384e6:pieces20:\(hash)e")))
        #expect(single.url("http://h/get?id=1", file: 0)?.absoluteString == "http://h/get?id=1")
        #expect(single.url("http://h/dir/", file: 0)?.absoluteString == "http://h/dir/a%20b")
        // The gap between the files is in our list but not in the torrent.
        let tree = try Metainfo(torrentFile: TorrentFixture.version2("r", [.init(["b"], size: 5, seed: 1), .init(["a", "c d"], size: 5, seed: 2)]).metainfo)
        let version2 = try #require(WebSeedAddresses(tree))
        #expect(tree.files.indices.map { version2.url("http://h", file: $0)?.absoluteString } == ["http://h/r/a/c%20d", nil, "http://h/r/b"])
    }

    @Test func strangersCannotPointItAtThisMac() {
        let live = NetworkPolicy.live
        for host in ["localhost", "LOCALHOST.", "a.localhost", "127.0.0.1", "127.9.9.9", "::1", "[::1]", "0.0.0.0", "::", ""] { #expect(!live.allowsWebSeed(host), "\(host)") }
        for host in ["mirror.invalid", "192.0.2.7", "2001:db8::1"] { #expect(live.allowsWebSeed(host), "\(host)") }
        #expect(!onlyHere.allowsWebSeed("mirror.invalid"))
    }

    // MARK: Choice of pieces

    private func picker(_ pieces: Int) throws -> (PiecePicker, Int) {
        let fixture = TorrentFixture.single("p", size: Int64(pieces) * 64 * 1024, pieceLength: 64 * 1024)
        let metainfo = try Metainfo(torrentFile: fixture.metainfo)
        var picker = PiecePicker(geometry: PieceGeometry(metainfo), verified: Bitfield(count: pieces), priorities: [Int?](repeating: 0, count: pieces))
        picker.webSeeds = 1
        return (picker, pieces)
    }

    @Test func piecesThatPeersLackComeFirst() throws {
        var (picker, count) = try picker(8)
        var have = Bitfield(count: count, filled: true)
        have[3] = false
        have[6] = false
        picker.addSource(have)
        let first = picker.claimPiece(for: -1), second = picker.claimPiece(for: -1)
        #expect(first.count == 4 && Set(first.map(\.piece)).count == 1)
        #expect(Set([first[0].piece, second[0].piece]) == [3, 6])
        // A piece that a peer has begun is left to it while there are others.
        let begun = picker.pick(for: 1, have: have, count: 1)[0].piece
        for _ in 0..<5 { #expect(picker.claimPiece(for: -1).first.map { $0.piece != begun && $0.offset == 0 } == true) }
        #expect(picker.claimPiece(for: -1).map(\.piece) == [begun, begun, begun])
        // At the very end it may ask for what the peer still owes.
        #expect(picker.claimPiece(for: -1).map(\.piece) == [begun])
        #expect(picker.claimPiece(for: -1).isEmpty)
    }

    @Test func aFailedPieceComesFromSomebodyElseIfThereIsAnybody() throws {
        var (picker, count) = try picker(1)
        func deliver(_ blocks: [BlockRequest], _ source: SourceID) {
            for block in blocks { _ = picker.receive(block, Data(count: block.length), from: source) }
        }
        deliver(picker.claimPiece(for: -1), -1)
        picker.pieceFailed(0, excluding: -1)
        // Nobody else: it may try again.
        let again = picker.claimPiece(for: -1)
        #expect(again.count == 4)
        deliver(again, -1)
        picker.pieceFailed(0, excluding: -1)
        picker.addSource(Bitfield(count: count, filled: true))
        #expect(picker.claimPiece(for: -1).isEmpty)
        #expect(picker.pick(for: 1, have: Bitfield(count: count, filled: true), count: 9).count == 4)
    }
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}

extension TorrentSession {
    fileprivate var strikesOfWebSeeds: [Int] { webSeeds.list.map(\.strikes) }
}
