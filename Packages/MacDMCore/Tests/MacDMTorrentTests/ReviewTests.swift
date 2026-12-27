import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Defects found by the review of the torrent client (docs/review-torrent.md). Each test failed before its fix.

private let nowhere = [["http://127.0.0.1:9/a"]]
private let blockSize = 16_384

private func payload(_ words: Int...) -> Data { words.reduce(Data()) { $0 + ScriptedPeer.word(UInt32($1)) } }

/// The other end of a connection without a network: what the client writes is kept, and is only taken
/// from it when the test says so.
final class PlayedStream: ByteStream {
    private struct State {
        var incoming = Data()
        var isAtEnd = false
        var reader: (minimum: Int, maximum: Int, done: @Sendable (Data, Bool) -> Void)?
        var written = Data()
        var unfinished: [@Sendable (Bool) -> Void] = []
        var isClosed = false
    }

    let remote: PeerAddress
    let transport = TorrentProgress.PeerRow.Transport.tcp
    let takesWrites: Bool
    private let state = Mutex(State())

    convenience init(_ number: Int, takesWrites: Bool = true) { self.init(host: "127.0.0.\(number)", takesWrites: takesWrites) }

    /// Nothing goes there: the stream is only played.
    init(host: String, takesWrites: Bool = true) {
        remote = PeerAddress(host: host, port: 50_000)!
        self.takesWrites = takesWrites
    }

    /// Writes that have not been taken.
    var unfinishedWrites: Int { state.withLock { $0.unfinished.count } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    var greeting: Data? { state.withLock { $0.written.count >= 68 ? Data($0.written.prefix(68)) : nil } }

    /// The messages so far, without our handshake.
    var messages: [(id: UInt8, payload: Data)] {
        var rest = state.withLock { $0.written }.dropFirst(68)
        var result: [(UInt8, Data)] = []
        while rest.count >= 4 {
            let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard rest.count >= 4 + length else { break }
            let body = rest.dropFirst(4).prefix(length)
            if let id = body.first { result.append((id, Data(body.dropFirst()))) }
            rest = rest.dropFirst(4 + length)
        }
        return result
    }

    func say(_ data: Data) {
        state.withLock { $0.incoming += data }
        deliver()
    }

    private func deliver() {
        let ready = state.withLock { state -> (() -> Void)? in
            guard let reader = state.reader, state.incoming.count >= reader.minimum || state.isClosed else { return nil }
            state.reader = nil
            let data = Data(state.incoming.prefix(reader.maximum))
            state.incoming = Data(state.incoming.dropFirst(data.count))
            let isClosed = state.isClosed
            return { reader.done(data, isClosed) }
        }
        ready?()
    }

    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) { completion(nil) }
    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        state.withLock { $0.reader = (minimum, maximum, completion) }
        deliver()
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        state.withLock {
            $0.written += data
            if !takesWrites { $0.unfinished.append(completion) }
        }
        if takesWrites { completion(true) }
    }

    func finishWriting() {}
    func close() {
        state.withLock { $0.isClosed = true }
        deliver()
    }
}

extension TorrentSession {
    func connect(_ stream: PlayedStream, _ fixture: TorrentFixture, reserved: PeerCapabilities = []) {
        let id = PeerID([UInt8]("-XX0001-played\(1_000 + nextSourceID)xx".utf8))!
        adopt(stream, PeerHandshake(capabilities: reserved, infoHash: Digest20(fixture.infoHash)!, peerID: id))
    }

    func peer(_ stream: PlayedStream) -> Peer? { peers.values.first { $0.stream === stream } }
    func isUnchoked(_ stream: PlayedStream) -> Bool { peer(stream).map { !$0.amChoking } ?? false }
    func isInterested(_ stream: PlayedStream) -> Bool { peer(stream)?.isInterested ?? false }
    func waitingUploads(_ stream: PlayedStream) -> Int { peer(stream)?.uploads.count ?? 0 }
    func markInterested(_ stream: PlayedStream) { peer(stream)?.isInterested = true }

    /// The best of them by far, once marked as snubbed. The other slot is given at random.
    func isUnchokedInARegularSlot(_ best: PlayedStream, among all: [PlayedStream]) -> Bool {
        for stream in all { peer(stream)?.isInterested = true }
        guard let peer = peer(best) else { return false }
        peer.isSnubbed = true
        peer.upload.update(now: .seconds(1))
        peer.upload.add(10_000_000)
        peer.upload.update(now: .seconds(2))
        guard peer.upload.bytesPerSecond > 0 else { return false }
        return (1...20).allSatisfy { round in
            rechoke(.seconds(1_000 + 40 * round))
            return !peer.amChoking
        }
    }

    /// On a busy Mac the moment may have passed before this looks; then there is nothing to pause.
    func pauseWhenFinishing() async {
        let deadline = ContinuousClock.now + .seconds(60)
        while [.preparing, .metadata, .checking, .downloading].contains(phase) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Still \(phase) after a minute")
                break
            }
            await Task.yield()
        }
        if phase == .finishing { await end(.pause) }
    }
}

/// A client on a clock that stands still, without anybody to talk to.
private func start(_ fixture: TorrentFixture, _ clock: ManualClock = ManualClock(), _ configure: (inout Settings) -> Void = { _ in }) async throws
    -> (client: TestClient, session: TorrentSession, job: Job, log: EventLog) {
    let client = try TestClient(clock: clock, configure) { $0.tracker = FakeTracker.peers { [] } }
    let job = try await client.job(fixture)
    let log = EventLog(client.client.start(job, resume: false))
    await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading }
    return (client, try #require(client.client.session(job.id)), job, log)
}

@Suite(.serialized) struct ReviewTests {
    // MARK: Hostile peers

    /// The window for uploads counted bytes only, so that blocks of one byte filled it with half a million
    /// disk reads and writes to a peer that never reads.
    @Test func tinyRequestsAreLimitedToo() async throws {
        let fixture = TorrentFixture.single("tiny.bin", size: mebibyte, trackers: nowhere)
        let client = try TestClient(clock: ManualClock(), environment: { $0.tracker = FakeTracker.peers { [] } })
        let (job, _) = try await client.seed(fixture)
        let session = try #require(client.client.session(job.id))
        let greedy = PlayedStream(2, takesWrites: false)
        await session.connect(greedy, fixture)
        greedy.say(ScriptedPeer.frame(2))
        await eventually { await session.isUnchoked(greedy) }
        greedy.say((0..<900).map { ScriptedPeer.frame(6, payload(0, $0, 1)) }.reduce(Data(), +))
        await eventually { greedy.messages.count { $0.id == 7 } >= 32 }
        await eventually { await session.waitingUploads(greedy) + greedy.messages.count { $0.id == 7 } == 900 }
        #expect(greedy.messages.count { $0.id == 7 } == 32)
        await client.client.shutDown()
    }

    /// Four who hold the last blocks and send only `unchoke` could keep a torrent from ever completing.
    @Test func peersThatOnlyUnchokeDoNotHoldBlocks() async throws {
        let fixture = TorrentFixture.single("held.bin", size: Int64(blockSize), pieceLength: blockSize, trackers: nowhere)
        let clock = ManualClock()
        let (client, session, _, log) = try await start(fixture, clock)
        let holders = (2..<6).map { PlayedStream($0) }
        for holder in holders {
            await session.connect(holder, fixture)
            holder.say(ScriptedPeer.frame(5, Data([0x80])) + ScriptedPeer.frame(1))
            await eventually { holder.messages.contains { $0.id == 6 } }
        }
        let honest = PlayedStream(6)
        await session.connect(honest, fixture)
        honest.say(ScriptedPeer.frame(5, Data([0x80])) + ScriptedPeer.frame(1))
        // On a busy Mac the client may sleep through some of these.
        for _ in 0..<100 where !honest.messages.contains(where: { $0.id == 6 }) {
            await clock.advance(by: .seconds(20))
            for holder in holders { holder.say(ScriptedPeer.frame(1)) }
            honest.say(Data(count: 4))
            _ = await session.now
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(honest.messages.contains { $0.id == 6 })
        honest.say(ScriptedPeer.frame(7, payload(0, 0) + fixture.data(offset: 0, length: blockSize)))
        await log.finish(within: .seconds(20))
        await client.client.shutDown()
    }

    /// Each `interested` made the client choose anew among all peers.
    @Test func repeatedInterestIsNoNews() async throws {
        let fixture = TorrentFixture.single("interest.bin", size: mebibyte, trackers: nowhere)
        let client = try TestClient(clock: ManualClock(), environment: { $0.tracker = FakeTracker.peers { [] } })
        let (job, _) = try await client.seed(fixture)
        let session = try #require(client.client.session(job.id))
        let (first, second) = (PlayedStream(2), PlayedStream(3))
        await session.connect(first, fixture)
        await session.connect(second, fixture)
        first.say(ScriptedPeer.frame(2))
        await eventually { await session.isUnchoked(first) }
        // Shows whether a choice was made.
        await session.markInterested(second)
        first.say(ScriptedPeer.frame(2) + ScriptedPeer.frame(20, Data([0]) + Data("de".utf8)))
        first.say(ScriptedPeer.frame(3))
        await eventually { await !session.isInterested(first) }
        #expect(await !session.isUnchoked(second))
        await client.client.shutDown()
    }

    /// A peer that did not deliver while we were downloading was out of the regular slots for as long as
    /// we seeded: nothing ever took the mark off again.
    @Test func whoWasSlowToGiveMayStillReceive() async throws {
        let fixture = TorrentFixture.single("slots", size: 100_000, trackers: nowhere)
        let client = try TestClient(clock: ManualClock(), { $0.torrentUploadSlots = 2 }) { $0.tracker = FakeTracker.peers { [] } }
        let (job, _) = try await client.seed(fixture)
        let session = try #require(client.client.session(job.id))
        let peers = (2...5).map { PlayedStream($0) }
        for peer in peers { await session.connect(peer, fixture) }
        #expect(await session.isUnchokedInARegularSlot(peers[0], among: peers))
        await client.client.shutDown()
    }

    // MARK: Private torrents (BEP 27)

    /// While the piece hashes of a version 2 magnet link were still on their way, a private torrent told
    /// peers the port of our DHT node, and called theirs.
    @Test func aPrivateTorrentWithoutItsPieceHashesKeepsTheDHTOut() async throws {
        let fixture = TorrentFixture.version2("secret", [.init(["a"], size: 600_000)], trackers: nowhere, isPrivate: true)
        let client = try TestClient(clock: ManualClock(), { $0.torrentDHTEnabled = true }, environment: { $0.tracker = FakeTracker.peers { [] } })
        // Keeps the DHT running.
        let open = TorrentFixture.single("open", size: 1_000, trackers: nowhere)
        _ = client.client.start(try await client.job(open), resume: false)
        let preview = try await client.client.inspect(.magnet("magnet:?xt=urn:btmh:1220\(fixture.infoHashV2Hex)"))
        let metainfo = try Metainfo(rawInfo: fixture.info, trackers: [], webSeeds: [])
        try TorrentFiles(paths: client.folder.paths).saveMetainfo(metainfo.torrentFile(), for: metainfo.infoHash)
        let job = Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
                      destinationDirectory: client.downloads.path(percentEncoded: false), status: .running, torrent: preview.state)
        _ = client.client.start(job, resume: true)
        let session = try #require(client.client.session(job.id))
        await eventually { await session.hashWork.pending != nil }
        await eventually { await session.services.peerSources.contains { $0.nodePort != nil } }
        let peer = PlayedStream(2)
        await session.connect(peer, fixture, reserved: [.dht, .extensionProtocol])
        await eventually { peer.messages.contains { $0.id == 20 } }
        #expect((peer.greeting?[27] ?? 1) & 1 == 0)
        #expect(!peer.messages.contains { $0.id == 9 })
        await client.client.shutDown()
    }

    /// Other clients take any number but 0 as private, so peers would be told to whom the owner's tracker does not know.
    @Test func anyNumberButZeroMeansPrivate() throws {
        for (value, isPrivate) in [("i1e", true), ("i2e", true), ("i0e", false)] {
            let info = Data("d6:lengthi1e4:name1:a12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaa7:private\(value)e".utf8)
            #expect(try Metainfo(rawInfo: info, trackers: [], webSeeds: []).isPrivate == isPrivate)
        }
    }

    /// `completed` was cancelled when the torrent stopped, and not said again because it might have
    /// arrived. When it had not even left, the tracker never counted the download.
    @Test func completedStillArrivesWhenTheTorrentStops() async throws {
        let fixture = TorrentFixture.single("counted.bin", size: 100_000, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let mayLeave = Mutex(false)
        let arrived = Mutex<[AnnounceEvent]>([])
        let tracker = FakeTracker { request, _ in
            if request.event == .completed { while !mayLeave.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) } }
            try Task.checkCancellation()
            arrived.withLock { $0.append(request.event) }
            return AnnounceResponse(interval: 1_800, peers: [PeerAddress(host: "127.0.0.1", port: port)!])
        }
        let clock = ManualClock()
        let leecher = try TestClient(clock: clock, environment: { $0.tracker = tracker })
        let job = try await leecher.job(fixture)
        _ = leecher.client.start(job, resume: false)
        let session = try #require(leecher.client.session(job.id))
        await eventually {
            await clock.advance(by: .milliseconds(200))
            return tracker.all.contains { $0.request.event == .completed }
        }
        // From here the clock stands still, so no limit runs out.
        // It does not seed, so it ends by itself.
        await eventually { await session.phase == .stopping }
        mayLeave.withLock { $0 = true }
        await session.ended()
        #expect(arrived.withLock { $0 } == [.started, .completed, .stopped])
        #expect(tracker.all.count { $0.request.event == .completed } == 1)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    // MARK: Data

    /// The files were in their place, but the record and the job still named the partial ones.
    @Test func aPauseWhileTheFilesGetTheirNamesKeepsTheDownload() async throws {
        let fixture = TorrentFixture.multiple("race", [.init(["a"], size: 70_000, seed: 1), .init(["b"], size: 70_000, seed: 2)], trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        let session = try #require(client.client.session(job.id))
        await session.pauseWhenFinishing()
        await eventually { log.isOver }
        let record = try #require(TorrentFiles(paths: client.folder.paths).loadResume(session.infoHash))
        #expect(FileManager.default.fileExists(atPath: record.path), "\(record.path)")
        if log.finished == nil {
            let again = EventLog(client.client.start(job, resume: true))
            let finished = try #require(await again.finish())
            #expect(URL(filePath: finished.partPath).lastPathComponent == "race")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: client.downloads.path(percentEncoded: false)) == ["race"])
        await client.client.shutDown()
        await seeder.client.shutDown()
    }

    /// A download from the web with the same name, in the same folder, was taken for the torrent's own.
    @Test func thePartialFileOfAnotherDownloadIsLeftAlone() async throws {
        let fixture = TorrentFixture.single("same.iso", size: Int64(blockSize), pieceLength: blockSize, trackers: nowhere)
        let client = try TestClient(clock: ManualClock(), environment: { $0.tracker = FakeTracker.peers { [] } })
        let other = client.downloads.appending(path: "same.iso.macdmpart")
        let content = Data("somebody else's".utf8)
        try content.write(to: other)
        try FileResumeStore(paths: client.folder.paths).save(ResumeState(jobID: UUID(), partPath: other.path(percentEncoded: false), total: 40_000, segments: []))
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading }
        let session = try #require(client.client.session(job.id))
        let peer = PlayedStream(2)
        await session.connect(peer, fixture)
        peer.say(ScriptedPeer.frame(5, Data([0x80])) + ScriptedPeer.frame(1))
        await eventually { peer.messages.contains { $0.id == 6 } }
        peer.say(ScriptedPeer.frame(7, payload(0, 0) + fixture.data(offset: 0, length: blockSize)))
        await log.finish()
        #expect(try Data(contentsOf: other) == content)
        await client.client.shutDown()
    }
}

/// A device on the local network could end the app with one answer.
/// A peer that says it has what nobody else has, sends one block of each piece and chokes, filled the
/// memory for started pieces: nothing else was ever fetched while it stayed.
@Test func piecesNobodyCanFinishMakeRoom() throws {
    let length = 4 * PieceGeometry.blockSize
    let geometry = PieceGeometry(try Metainfo(torrentFile: TorrentFixture.single("g", size: Int64(10 * length), pieceLength: length).metainfo))
    var rare = Bitfield(count: 10), common = Bitfield(count: 10)
    for piece in 0..<4 { rare[piece] = true }
    for piece in 4..<10 { common[piece] = true }
    var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 10), priorities: Array(repeating: 0, count: 10), cacheLimit: 2 * length)
    picker.addSource(rare)
    picker.addSource(common)
    for request in picker.pick(for: 1, have: rare, count: 8) where request.offset == 0 {
        _ = picker.receive(request, Data(count: request.length), from: 1)
    }
    // As long as they are on their way, they are kept.
    #expect(picker.pick(for: 2, have: common, count: 8).isEmpty)
    picker.releaseAll(of: 1)
    let blocks = picker.pick(for: 2, have: common, count: 8)
    #expect(blocks.count == 8 && blocks.allSatisfy { common[$0.piece] } && picker.bufferedBytes == 2 * length)
    // What was given up is fetched from the beginning once there is room again.
    picker.releaseAll(of: 2)
    #expect(picker.pick(for: 1, have: rare, count: 8).count == 8)
}

@Test func manyInterimAnswersOfARouterAreRead() async {
    let interim = Data("HTTP/1.1 100 \r\n\r\n".utf8)
    var data = Data(capacity: HTTPReply.limit)
    while data.count + interim.count + 40 < HTTPReply.limit { data += interim }
    data += Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)
    let reply = await withCheckedContinuation { continuation in
        // The stack of a dispatch thread.
        let thread = Thread { [data] in continuation.resume(returning: HTTPReply.parse(data, isAtEnd: false)) }
        thread.stackSize = 512 * 1024
        thread.start()
    }
    // Refused or read, but not at the price of the stack.
    #expect(reply == .invalid || reply == .complete(HTTPReply(status: 200, body: Data("ok".utf8))))
}

/// Processor time of `work` on a thread of its own, which does not depend on what else the Mac does.
private func processorTime(_ work: @escaping @Sendable () -> Void) async -> Duration {
    await withCheckedContinuation { continuation in
        let thread = Thread {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            work()
            continuation.resume(returning: .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)))
        }
        thread.start()
    }
}

/// Every folder of every path was kept as a string: gigabytes for a torrent file of 10 MiB.
@Test func deepPathsAreCheapToCheck() async {
    let depth = 500
    let files = (0..<600).map { number in
        "d6:lengthi1e4:pathl4:\(1_000 + number)" + String(repeating: "1:a", count: depth) + "ee"
    }.joined()
    let torrent = Data("d4:infod5:filesl\(files)e4:name1:x12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaaee".utf8)
    let time = await processorTime { #expect((try? Metainfo(torrentFile: torrent))?.files.count == 600) }
    #expect(time < .seconds(4))
}

/// Something put into our hidden folder, by the Finder for example, made a download that had everything
/// fail at the end, and again at each attempt.
@Test func strangeFilesAmongThePaddingDoNotStopTheEnd() async throws {
    let folder = try TemporaryDirectory()
    let fixture = TorrentFixture.multiple("s", [.init(["a"], size: 20_000, seed: 1), .init(["b"], size: 20_000, seed: 2)], pieceLength: 16_384)
    let metainfo = try Metainfo(torrentFile: fixture.metainfo)
    let layout = FileLayout(directory: folder.url.path(percentEncoded: false), root: "s.macdmpart", metainfo: metainfo, wanted: [true, false])
    let storage = TorrentStorage(geometry: PieceGeometry(metainfo), layout: layout, isWritable: true)
    _ = try await storage.prepare()
    try await storage.write(fixture.data(offset: 16_384, length: 16_384), piece: 1)
    let stray = folder.url.appending(path: "s.macdmpart/.macdm-pad/.DS_Store")
    try Data("x".utf8).write(to: stray)
    let final = try await storage.finish(name: "s", magnet: "magnet:?xt=urn:btih:\(fixture.infoHashHex)")
    #expect(final == folder.url.appending(path: "s").path(percentEncoded: false))
    // Not ours, so it stays.
    #expect(try Data(contentsOf: URL(filePath: final).appending(path: ".macdm-pad/.DS_Store")) == Data("x".utf8))
}

// MARK: - Damaged input

/// The small parsers that had no such test: whatever arrives, they answer or refuse.
@Suite struct ParserFuzz {
    private static func damaged(_ data: Data, _ random: inout SeededGenerator) -> Data {
        var bytes = [UInt8](data)
        for _ in 0..<Int.random(in: 0...4, using: &random) {
            switch Int.random(in: 0..<4, using: &random) {
            case 0 where !bytes.isEmpty: bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: .min ... .max, using: &random)
            case 1: bytes.insert(.random(in: 0x20...0x7E, using: &random), at: Int.random(in: 0...bytes.count, using: &random))
            case 2 where !bytes.isEmpty: bytes.remove(at: Int.random(in: 0..<bytes.count, using: &random))
            default:
                // A part of it once more somewhere else.
                guard bytes.count > 1 else { continue }
                let start = Int.random(in: 0..<bytes.count, using: &random)
                let part = bytes[start..<min(bytes.count, start + Int.random(in: 1...20, using: &random))]
                bytes.insert(contentsOf: Array(part), at: Int.random(in: 0...bytes.count, using: &random))
            }
        }
        if Int.random(in: 0..<8, using: &random) == 0 { bytes = Array(bytes.prefix(.random(in: 0...bytes.count, using: &random))) }
        // Slices do not start at 0.
        return (Data([0]) + bytes).dropFirst()
    }

    @Test @Simulation func routersTrackersAndNeighbours() throws {
        let device = Data([192, 168, 1, 1])
        let nonce = Data(1...12)
        let location = try #require(DeviceURL("http://192.168.1.1:5000/root.xml", on: device))
        let hashes = [Digest20(Data(repeating: 1, count: 20))!, Digest20(Data(repeating: 2, count: 20))!]
        let description = Data("""
            <?xml version="1.0"?><root><URLBase>http://192.168.1.1:5000/</URLBase><device><serviceList><service>\
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>/ctl?a=1</controlURL></service></serviceList></device></root>
            """.utf8)
        let search = Data("HTTP/1.1 200 OK\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\nLOCATION: http://192.168.1.1:5000/root.xml\r\n\r\n".utf8)
        let pcp = Data([2, 0x81, 0, 0, 0, 0, 0x1C, 0x20]) + Data(count: 16) + nonce + Data([6, 0, 0, 0, 0x1A, 0xE1, 0x1A, 0xE1]) + Data(count: 10) + Data([0xFF, 0xFF, 1, 2, 3, 4])
        let plain = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        let chunked = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;x=y\r\nhello\r\n0\r\n\r\n".utf8)
        let lsd = LocalAnnouncement(port: 6_881, infoHashes: hashes, cookie: "abc").encoded(for: .ipv4)
        let tracker = Data("d8:completei3e10:incompletei4e8:intervali1800e12:min intervali60e5:peers12:abcdefghijkl6:peers618:abcdefghijklmnopqre".utf8)
        let list = Data("d8:intervali1800e5:peersld2:ip9:127.0.0.17:peer id20:aaaaaaaaaaaaaaaaaaaa4:porti6881eeee".utf8)
        let scrape = Data("d5:filesd20:".utf8) + hashes[0].bytes + Data("d8:completei1e10:downloadedi2e10:incompletei3eee5:flagsd20:min_request_intervali900eee".utf8)
        let udp = Data([0, 0, 0, 1, 0, 0, 0, 9, 0, 0, 7, 8, 0, 0, 0, 1, 0, 0, 0, 2]) + Data(1...18)
        let udpScrape = Data([0, 0, 0, 2, 0, 0, 0, 9]) + Data(1...24)

        // Untouched, each of them is understood.
        #expect(PCP.answer(pcp, .tcp, port: 6_881, nonce: nonce) == .mapped(.init(externalPort: 6_881, externalAddress: Data([1, 2, 3, 4]), lifetime: 7_200)))
        #expect(SSDP.location(search, from: device) == location)
        #expect(UPnPService.find(in: description, from: location).count == 1)
        #expect(HTTPReply.parse(chunked, isAtEnd: false) == .complete(HTTPReply(status: 200, body: Data("hello".utf8))))
        #expect(LocalAnnouncement(lsd)?.infoHashes == hashes)
        #expect(try HTTPTracker.parse(list).get().peers.count == 1)
        #expect(try Scrape.parse(scrape, hashes).get().torrents.count == 1)

        var random = SeededGenerator(state: 53)
        for _ in 0..<4_000 {
            _ = PCP.answer(Self.damaged(pcp, &random), .tcp, port: 6_881, nonce: nonce)
            for kind in MappedProtocol.allCases { _ = NATPMP.mapAnswer(Self.damaged(Data([0, 129, 0, 0, 0, 0, 0, 1, 0x1A, 0xE1, 0x1A, 0xE1, 0, 0, 0x1C, 0x20]), &random), kind, port: 6_881) }
            _ = NATPMP.addressAnswer(Self.damaged(Data([0, 128, 0, 0, 0, 0, 0, 1, 1, 2, 3, 4]), &random))
            for url in [SSDP.location(Self.damaged(search, &random), from: device)] + UPnPService.find(in: Self.damaged(description, &random), from: location).map(\.control) {
                // Never another machine than the one that answered, and never a second line in the request.
                if let url { #expect(url.address == device && url.path.hasPrefix("/") && !url.path.contains { $0.isWhitespace || $0.isNewline }) }
            }
            for reply in [plain, chunked] {
                if case .complete(let answer) = HTTPReply.parse(Self.damaged(reply, &random), isAtEnd: Bool.random(using: &random)) {
                    #expect(answer.body.count < 200)
                    _ = UPnPService.outcome(answer, "AddPortMapping")
                }
            }
            if let message = LocalAnnouncement(Self.damaged(lsd, &random)) { #expect(message.port != 0 && message.infoHashes.count <= LocalAnnouncement.maximumHashes) }
            for body in [tracker, list] {
                if case .success(let answer)? = try? HTTPTracker.parse(Self.damaged(body, &random)) { #expect(answer.peers.allSatisfy { $0.port != 0 }) }
            }
            _ = try? Scrape.parse(Self.damaged(scrape, &random), hashes)
            _ = try? UDPTracker.parseAnnounce(Self.damaged(udp, &random), isIPv6: Bool.random(using: &random))
            _ = try? UDPTracker.parseConnect(Self.damaged(udp, &random))
            _ = try? UDPTracker.parseScrape(Self.damaged(udpScrape, &random), hashes)
        }
    }

    /// A peer that acknowledges what it likes while we send to it: the counts stay right, and all ends.
    @Test @Simulation func acknowledgementsOfAnyKind() {
        var random = SeededGenerator(state: 54)
        for round in 0..<60 {
            // Also around the end of the sequence numbers.
            let first = UInt16.random(in: 65_000...65_535, using: &random)
            let syn = UTPPacket(kind: .syn, connectionID: 100, window: 1_000_000, sequence: 500)
            let connection = UTPConnection(accepting: syn, sequence: first, now: .zero)
            var now = Duration.zero
            var last = first &- 1
            var peerSequence: UInt16 = 501
            for _ in 0..<400 where connection.state != .over {
                now += .milliseconds(Int.random(in: 0...400, using: &random))
                if Int.random(in: 0..<3, using: &random) == 0 { connection.write(Data(count: .random(in: 1...40_000, using: &random)), now) { _ in } }
                if Int.random(in: 0..<4, using: &random) == 0 { connection.tick(now) }
                let sent = connection.outstandingCount
                if Bool.random(using: &random) { last = last &+ UInt16(Int.random(in: 0...max(1, sent), using: &random)) }
                var packet = UTPPacket(kind: round % 3 == 0 ? .data : .state, connectionID: 101, timestamp: .random(in: .min ... .max, using: &random),
                                       timestampDifference: .random(in: 0...200_000, using: &random), window: [0, 1, 1_500, 1_000_000].randomElement(using: &random)!,
                                       sequence: peerSequence, acknowledgement: Int.random(in: 0..<10, using: &random) == 0 ? .random(in: .min ... .max, using: &random) : last)
                if packet.kind == .data {
                    packet.payload = Data(count: .random(in: 1...1_400, using: &random))
                    peerSequence &+= UInt16.random(in: 0...2, using: &random)
                }
                if Bool.random(using: &random) {
                    packet.selectiveAck = Data((0..<4 * Int.random(in: 1...63, using: &random)).map { _ in Bool.random(using: &random) ? 0xFF : .random(in: .min ... .max, using: &random) })
                }
                connection.receive(packet, now)
                connection.acknowledgeIfNeeded(now)
                connection.outgoing = []
                let callbacks = connection.callbacks
                connection.callbacks = []
                for callback in callbacks { callback() }
                #expect(connection.inFlight >= 0 && connection.unconfirmed >= connection.inFlight && connection.outstandingCount <= UTPConnection.maximumOutstanding)
                #expect(connection.bufferedBytes <= UTPConnection.maximumReceiveBuffer + 1_400)
            }
        }
    }
}
