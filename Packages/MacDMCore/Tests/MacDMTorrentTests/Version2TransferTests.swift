import CryptoKit
import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

private struct NoTCP: StreamConnecting {
    func stream(to address: PeerAddress) -> (any ByteStream)? { nil }
}

// Version 2 and hybrid torrents between clients in this process, over loopback (spec/13 section 17).
@Suite(.serialized) struct Version2TransferTests {
    private static let files: [TorrentFixture.File] = [
        .init(["one.bin"], size: 3 * mebibyte + 5, seed: 1), .init(["sub", "exact.bin"], size: 256 * 1024, seed: 2), .init(["sub", "small"], size: 77, seed: 3),
        .init(["empty"], size: 0), .init(["two.bin"], size: mebibyte + 256 * 1024 + 1, seed: 4),
    ]

    /// Every file on disk hashes to the root in the torrent.
    private func rootsMatch(_ fixture: TorrentFixture, _ root: URL) throws -> Bool {
        let parsed = try Metainfo(torrentFile: fixture.metainfo)
        return try parsed.visibleFiles.allSatisfy { index in
            let url = parsed.isSingleFile ? root : parsed.files[index].path.reduce(root) { $0.appending(path: $1) }
            let data = try Data(contentsOf: url)
            return data.isEmpty ? parsed.v2?.roots[index] == nil : MerkleTree(MerkleTree.leaves([data])).root == parsed.v2?.roots[index]
        }
    }

    private func magnetJob(_ client: TestClient, _ uri: String) async throws -> Job {
        let preview = try await client.client.inspect(.magnet(uri))
        var state = preview.state
        state.seedPolicy = .stopWhenComplete
        return Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)],
                   destinationDirectory: client.downloads.path(percentEncoded: false), status: .running, torrent: state)
    }

    private func stored(_ client: TestClient, _ hash: String) throws -> Metainfo {
        let data = try #require(TorrentFiles(paths: client.folder.paths).loadMetainfo(InfoHash(v1: Digest20(hex: hash)!)))
        return try Metainfo(torrentFile: data)
    }

    /// Answers by info-hash, so that each peer is found in its own swarm only.
    private func tracker(_ ports: @escaping @Sendable (Data) -> [UInt16]) -> FakeTracker {
        FakeTracker { request, _ in
            AnnounceResponse(interval: 1800, peers: ports(request.infoHash.bytes).compactMap { PeerAddress(host: "127.0.0.1", port: $0) })
        }
    }

    private static func answer(_ fixture: TorrentFixture) -> @Sendable (ScriptedSeeder.HashQuestion) -> Data? {
        let trees = Dictionary(fixture.files.filter { !$0.isPadding && $0.content.size > 0 }.map { TestMerkleTree($0.content) }.map { ($0.root, $0) }) { first, _ in first }
        return { question in trees[question.root]?.answer(layer: question.layer, index: question.index, length: question.length, proofLayers: question.proofLayers) }
    }

    private static func bytes(_ fixture: TorrentFixture) -> @Sendable (Int64, Int) -> Data? { { fixture.data(offset: $0, length: $1) } }

    @Test(arguments: [false, true]) func T37_version2BetweenTwoClients(isSingle: Bool) async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = isSingle ? TorrentFixture.version2("v2 file.bin", [.init(["v2 file.bin"], size: 20 * mebibyte + 3)], trackers: [[tracker.httpURL]])
            : TorrentFixture.version2("v2", Self.files, trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let leecher = try TestClient()
        let job = try await leecher.job(fixture)
        #expect(job.torrent?.infoHash == String(fixture.infoHashV2Hex.prefix(40)) && job.torrent?.infoHashV2 == fixture.infoHashV2Hex)
        #expect(job.torrent?.metaVersion == .v2)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        let root = URL(filePath: finished.partPath)
        #expect(finished.bytes == fixture.contentLength && log.lastState?.downloadedBytes == fixture.contentLength)
        #expect(fixture.matches(root))
        #expect(try rootsMatch(fixture, root))
        let names = try FileManager.default.contentsOfDirectory(atPath: leecher.downloads.path(percentEncoded: false))
        #expect(names == [fixture.name])
        if !isSingle {
            #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
                == ["empty", "one.bin", "sub", "sub/exact.bin", "sub/small", "two.bin"])
        }
        #expect(tracker.announces().allSatisfy { $0.infoHash == String(fixture.infoHashV2Hex.prefix(40)) })
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T38_aHybridUsesPeersOfBothSwarms() async throws {
        let fixture = TorrentFixture.version2("both", Self.files, .hybrid, trackers: [["http://127.0.0.1:9/a"]])
        let (v1, v2) = (fixture.infoHash, try #require(fixture.infoHashV2).prefix(20))
        let old = try await ScriptedSeeder.start(fixture, peerID: "-XX0001-version1only", knows: [v1], answer: Self.bytes(fixture))
        let new = try await ScriptedSeeder.start(fixture, peerID: "-XX0002-version2only", knows: [Data(v2)], hashes: Self.answer(fixture), answer: Self.bytes(fixture))
        let ports = (old.port, new.port)
        let fake = tracker { $0 == v1 ? [ports.0] : [ports.1] }
        // Plain, because an obfuscated handshake would be taken for an info-hash.
        let leecher = try TestClient { $0.torrentEncryption = .off } environment: { $0.tracker = fake }
        // Slow enough for both to get a share.
        let job = try await leecher.job(fixture) { $0.speedLimit = 3 << 20 }
        #expect(job.torrent?.metaVersion == .hybrid && job.torrent?.infoHash == fixture.infoHashHex)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        let root = URL(filePath: finished.partPath)
        #expect(fixture.matches(root))
        #expect(try rootsMatch(fixture, root))
        #expect(old.served > 0 && new.served > 0, "\(old.served) \(new.served)")
        #expect(Set(old.asked) == [v1] && Set(new.asked) == [Data(v2)])
        // Padding is neither asked for nor written.
        #expect(old.served + new.served >= Int(fixture.contentLength / 16_384))
        #expect(log.lastState?.downloadedBytes == fixture.contentLength)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
            == ["empty", "one.bin", "sub", "sub/exact.bin", "sub/small", "two.bin"])
        await leecher.client.shutDown()
        // Both swarms hear of the beginning and the end.
        for hash in [v1, Data(v2)] {
            let events = fake.all.filter { $0.request.infoHash.bytes == hash }.map(\.request.event)
            #expect(events.first == .started && events.last == .stopped && events.contains(.completed))
        }
    }

    @Test func aVersion1PeerCanFetchTheWholeStreamOfAHybrid() async throws {
        // A version 1 client also asks for the padding, and must get it as zeros.
        let fixture = TorrentFixture.version2("old", [.init(["a"], size: 20_000), .init(["b"], size: 40_000, seed: 2)], .hybrid, pieceLength: 32_768)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let peer = ScriptedPeer.connect(toPort: try #require(seeder.client.portStatus.listening))
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-abcdefghijkl", reserved: [UInt8](repeating: 0, count: 8)) + ScriptedPeer.frame(2))
        let greeting = try await peer.receive(exactly: 68)
        #expect(Data(greeting[28..<48]) == fixture.infoHash && greeting[27] & 0x10 != 0)
        while let message = try await peer.receiveMessage(), message.id != 1 {}
        for piece in 0..<3 {
            let length = piece == 2 ? 7_232 : 32_768
            try await peer.send(ScriptedPeer.frame(6, ScriptedPeer.word(UInt32(piece)) + ScriptedPeer.word(0) + ScriptedPeer.word(UInt32(length))))
            var message = try await peer.receiveMessage()
            while message?.id != 7 { message = try await peer.receiveMessage() }
            #expect(message?.payload.dropFirst(8) == fixture.data(offset: Int64(piece) * 32_768, length: length))
        }
        // With the reserved bit it is raised to version 2.
        let modern = ScriptedPeer.connect(toPort: try #require(seeder.client.portStatus.listening))
        try await modern.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0002-abcdefghijkl", reserved: [0, 0, 0, 0, 0, 0, 0, 0x10]))
        let answer = try await modern.receive(exactly: 68)
        #expect(Data(answer[28..<48]) == fixture.infoHashV2?.prefix(20))
        await seeder.client.shutDown()
    }

    @Test func aPeerOfUnknownSwarmIsTriedUnderBothHashes() async throws {
        let fixture = TorrentFixture.version2("unknown", [.init(["a"], size: 600_000)], .hybrid, trackers: [["http://127.0.0.1:9/a"]])
        let v2 = Data(try #require(fixture.infoHashV2).prefix(20))
        let peer = try await ScriptedSeeder.start(fixture, knows: [v2], answer: Self.bytes(fixture))
        // Plain, so that each attempt is one connection.
        let leecher = try TestClient { $0.torrentEncryption = .off } environment: { $0.tracker = FakeTracker.peers { [] } }
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await session.phase == .downloading }
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: peer.port)!], .exchange)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(peer.asked == [fixture.infoHash, v2])
        await leecher.client.shutDown()
    }

    @Test(arguments: [false, true]) func T39_hashSetsThatDisagree(fromMagnet: Bool) async throws {
        let content: [TorrentFixture.File] = [.init(["evil.bin"], size: 600_000)]
        // The version 1 hashes describe other bytes.
        let other = TorrentFixture.version2("evil.bin", [.init(["evil.bin"], size: 600_000, seed: 9)], .hybrid)
        let pieces = other.info.suffix(61).prefix(60)
        let fixture = TorrentFixture.version2("evil.bin", content, .hybrid, trackers: [["http://127.0.0.1:9/a"]], pieces: Data(pieces))
        #expect(throws: Never.self) { try Metainfo(torrentFile: fixture.metainfo) }
        // One peer has what version 1 describes, one what version 2 does.
        for (seeder, isV1) in [(other, true), (fixture, false)] {
            let wire = isV1 ? fixture.infoHash : Data(try #require(fixture.infoHashV2).prefix(20))
            let peer = try await ScriptedSeeder.start(fixture, knows: [wire], hashes: Self.answer(fixture), answer: Self.bytes(seeder))
            let port = peer.port
            let leecher = try TestClient { _ in } environment: { $0.tracker = tracker { $0 == wire ? [port] : [] } }
            let job: Job
            if fromMagnet {
                // The metadata without the piece layers, as after a magnet link.
                let info = try Metainfo(rawInfo: fixture.info, trackers: [["http://127.0.0.1:9/a"]], webSeeds: [])
                try TorrentFiles(paths: leecher.folder.paths).saveMetainfo(info.torrentFile(), for: info.infoHash)
                job = try await magnetJob(leecher, "magnet:?xt=urn:btih:\(fixture.infoHashHex)")
            } else {
                job = try await leecher.job(fixture)
            }
            let log = EventLog(leecher.client.start(job, resume: false))
            // From a magnet link: by SHA-1 alone the version 2 bytes are simply wrong. The piece hashes show more.
            await eventually { log.isOver }
            #expect(log.failure == .hybridMismatch, "\(isV1)")
            #expect(log.finished == nil)
            await leecher.client.shutDown()
        }
    }

    @Test func T40_aCorruptBlockIsProvenAndItsSenderStruck() async throws {
        let fixture = TorrentFixture.version2("t40.bin", [.init(["t40.bin"], size: 16 * mebibyte)], pieceLength: 1 << 20, trackers: [["http://127.0.0.1:9/a"]])
        // Every sixteenth block is wrong; its hashes are right.
        let bad = try await ScriptedSeeder.start(fixture, hashes: Self.answer(fixture)) { offset, length in
            var data = fixture.data(offset: offset, length: length)
            if offset / 16_384 % 16 == 3 { data[data.startIndex] ^= 1 }
            return data
        }
        let good = try TestClient()
        try await good.seed(fixture)
        let ports = [bad.port, try #require(good.client.portStatus.listening)]
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { ports } }
        let job = try await leecher.job(fixture) { $0.speedLimit = 6 << 20 }
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await !session.banned.isEmpty }
        #expect(await session.banned.map(\.port) == [bad.port])
        #expect(await session.strikes.filter { $0.key.port != bad.port }.isEmpty)
        let refuted = await session.hashWork.refuted
        #expect(refuted >= 3)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        // The proof settled each piece; nothing had to be found out by fetching a piece again from one source.
        #expect(await session.suspects.isEmpty)
        await leecher.client.shutDown()
        await good.client.shutDown()
    }

    @Test func T40_withoutAnyProofTheOldWayStillWorks() async throws {
        // Both peers reject every hash request.
        let fixture = TorrentFixture.version2("t40b.bin", [.init(["t40b.bin"], size: 8 * mebibyte)], trackers: [["http://127.0.0.1:9/a"]])
        let bad = try await ScriptedSeeder.start(fixture, peerID: "-XX0001-badbadbadbad") { offset, length in Data(count: length) }
        let good = try await ScriptedSeeder.start(fixture, peerID: "-XX0002-goodgoodgood", answer: Self.bytes(fixture))
        let ports = [bad.port, good.port]
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { ports } }
        let job = try await leecher.job(fixture) { $0.speedLimit = 4 << 20 }
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await !session.banned.isEmpty }
        #expect(await session.banned.map(\.port) == [bad.port])
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(!bad.hashQuestions.isEmpty || !good.hashQuestions.isEmpty)
        await leecher.client.shutDown()
    }

    @Test func T41_version2MagnetFromAPeer() async throws {
        let tracker = try await TorrentTracker.start()
        // Small pieces: 700 of them in one file, so that its layer takes two requests with proofs.
        let fixture = TorrentFixture.version2("magnet", [.init(["big"], size: 700 * 16_384 - 9), .init(["dir", "other"], size: 100_000, seed: 2), .init(["tiny"], size: 4)],
                                              pieceLength: 16_384, trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let leecher = try TestClient()
        let job = try await magnetJob(leecher, "magnet:?xt=urn:btmh:1220\(fixture.infoHashV2Hex)&tr=\(tracker.httpURL)")
        #expect(job.torrent?.metadataComplete == false && job.torrent?.infoHashV2 == fixture.infoHashV2Hex && job.torrent?.metaVersion == nil)
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        let root = URL(filePath: finished.partPath)
        #expect(fixture.matches(root))
        #expect(try rootsMatch(fixture, root))
        #expect(log.lastState?.metadataComplete == true && log.lastState?.metaVersion == .v2 && log.lastState?.files.count == 3)
        // What is stored is a complete torrent file: byte for byte what the seeder has, but for the trackers.
        let stored = try stored(leecher, fixture.infoHashHex)
        let original = try Metainfo(torrentFile: fixture.metainfo)
        #expect(stored.rawInfo == fixture.info && stored.v2 == original.v2)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test(arguments: [TorrentFixture.Version.v2, .hybrid]) func T41_magnetOverUTPAlone(_ version: TorrentFixture.Version) async throws {
        let fixture = TorrentFixture.version2("over utp", Self.files, version, trackers: [["http://127.0.0.1:9/a"]])
        let v2 = Data(try #require(fixture.infoHashV2).prefix(20))
        let seeder = try TestClient { $0.torrentUTPEnabled = true } environment: {
            $0.tracker = FakeTracker.peers { [] }
            $0.connector = NoTCP()
        }
        let seeding = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        // Found in the version 2 swarm only.
        let fake = tracker { $0 == v2 ? [port] : [] }
        let leecher = try TestClient { $0.torrentUTPEnabled = true } environment: {
            $0.tracker = fake
            $0.connector = NoTCP()
        }
        let job = try await magnetJob(leecher, "magnet:?xt=urn:btmh:1220\(fixture.infoHashV2Hex)&tr=http://127.0.0.1:9/a")
        let log = EventLog(leecher.client.start(job, resume: false))
        let isConnected = await eventually(within: .seconds(45)) { await seeder.client.torrentSnapshot(seeding.job.id)?.peers.first?.transport == .utp }
        if !isConnected {
            let known = await leecher.client.session(job.id)?.known.values.map { "failures \($0.failures), connection \(String(describing: $0.connection))" }
            Issue.record("Not connected: seeder tcp \(port) udp \(String(describing: seeder.client.udp.openPort)), leecher tcp \(String(describing: leecher.client.portStatus.listening)) udp \(String(describing: leecher.client.udp.openPort)), known \(String(describing: known)), utp \(await seeder.client.utp.connectionCount) \(await leecher.client.utp.connectionCount)")
        }
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(try rootsMatch(fixture, URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func pieceLayersAreAskedForInBoundsAndRefusalIsSurvived() async throws {
        let fixture = TorrentFixture.version2("layers.bin", [.init(["layers.bin"], size: 1_100 * 16_384)], pieceLength: 16_384, trackers: [["http://127.0.0.1:9/a"]])
        let answer = Self.answer(fixture)
        // One rejects everything, one lies, one is honest. All have the pieces.
        let refusing = try await ScriptedSeeder.start(fixture, peerID: "-XX0001-refusesalway", answer: Self.bytes(fixture))
        let lying = try await ScriptedSeeder.start(fixture, peerID: "-XX0002-lieslieslies", hashes: { question in
            answer(question).map { var data = $0; data[data.startIndex + 40] ^= 1; return data }
        }, answer: Self.bytes(fixture))
        let ports = Mutex([refusing.port, lying.port])
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { ports.withLock { $0 } } }
        // Stored after the metadata came, before the piece hashes did.
        let info = try Metainfo(rawInfo: fixture.info, trackers: [["http://127.0.0.1:9/a"]], webSeeds: [])
        #expect(info.filesWithoutLayer.count == 1)
        try TorrentFiles(paths: leecher.folder.paths).saveMetainfo(info.torrentFile(), for: info.infoHash)
        let job = try await magnetJob(leecher, "magnet:?xt=urn:btmh:1220\(fixture.infoHashV2Hex)")
        let log = EventLog(leecher.client.start(job, resume: false))
        let session = try #require(leecher.client.session(job.id))
        await eventually { await session.strikes.values.reduce(0, +) >= 3 }
        #expect(await session.banned.map(\.port) == [lying.port])
        let (content, pending) = (await session.content, await session.hashWork.pending)
        #expect(content == nil && pending != nil)
        // Each request once; not again after the rejection.
        await eventually { refusing.hashQuestions.count >= 3 }
        #expect(Set(refusing.hashQuestions.map(\.index)) == [0, 512, 1_024] && refusing.hashQuestions.count == 3)

        let honest = try await ScriptedSeeder.start(fixture, peerID: "-XX0003-honesthonest", hashes: answer, answer: Self.bytes(fixture))
        await session.addPeers([PeerAddress(host: "127.0.0.1", port: honest.port)!], .tracker)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        // 1,100 pieces are three requests of 512, each with proofs up to the root.
        for question in honest.hashQuestions { #expect(question.length == 512 && question.layer == 0 && question.proofLayers == 10) }
        #expect(Set(honest.hashQuestions.map(\.index)) == [0, 512, 1_024])
        await leecher.client.shutDown()
    }

    @Test(arguments: [false, true]) func T41_hybridMagnets(byVersion2Hash: Bool) async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.version2("hybrid magnet", Self.files, .hybrid, trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let leecher = try TestClient()
        let uri = byVersion2Hash ? "urn:btmh:1220\(fixture.infoHashV2Hex)" : "urn:btih:\(fixture.infoHashHex)"
        let job = try await magnetJob(leecher, "magnet:?xt=\(uri)&tr=\(tracker.httpURL)")
        let log = EventLog(leecher.client.start(job, resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        let state = try #require(log.lastState)
        // The job keeps the name it began with, and knows the rest.
        #expect(state.infoHash == job.torrent?.infoHash && state.infoHashV2 == fixture.infoHashV2Hex && state.metaVersion == .hybrid)
        await leecher.client.shutDown()
        #expect(try stored(leecher, state.infoHash).filesWithoutLayer.isEmpty)
        // It joined the other swarm once it knew of it.
        let mine = tracker.announces().filter { announce in tracker.announces().first.map { $0.peerID != announce.peerID } ?? false }
        #expect(Set(mine.map(\.infoHash)) == [fixture.infoHashHex, String(fixture.infoHashV2Hex.prefix(40))])
        await seeder.client.shutDown()
    }

    @Test func aHybridMagnetWorksWithVersion1PeersAlone() async throws {
        let fixture = TorrentFixture.version2("alone", Self.files, .hybrid, trackers: [["http://127.0.0.1:9/a"]])
        let v1 = fixture.infoHash
        let peer = try await ScriptedSeeder.start(fixture, knows: [v1], answer: Self.bytes(fixture))
        let port = peer.port
        let folder = try TemporaryDirectory()
        let first = try TestClient(folder: folder) { _ in } environment: { $0.tracker = tracker { $0 == v1 ? [port] : [] } }
        let info = try Metainfo(rawInfo: fixture.info, trackers: [["http://127.0.0.1:9/a"]], webSeeds: [])
        try TorrentFiles(paths: folder.paths).saveMetainfo(info.torrentFile(), for: info.infoHash)
        var job = try await magnetJob(first, "magnet:?xt=urn:btih:\(fixture.infoHashHex)")
        job.speedLimit = 1 << 20
        let log = EventLog(first.client.start(job, resume: false))
        await eventually { (log.progress.last?.received ?? 0) > mebibyte }
        // Interrupted: what SHA-1 alone vouches for is compared after the restart, from the disk.
        await first.client.pause(job.id)
        await eventually { log.isOver }
        #expect(log.paused != nil && peer.hashQuestions.isEmpty)
        #expect(try stored(isStored: folder, fixture.infoHashHex).filesWithoutLayer.count == 2)

        let second = try TestClient(folder: folder) { _ in } environment: { $0.tracker = tracker { $0 == v1 ? [port] : [] } }
        job.speedLimit = nil
        let finished = try #require(await EventLog(second.client.start(job, resume: true)).finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(try rootsMatch(fixture, URL(filePath: finished.partPath)))
        await second.client.shutDown()
        // The piece hashes were computed from the files and stored.
        await eventually { (try? stored(isStored: folder, fixture.infoHashHex))?.filesWithoutLayer.isEmpty == true }
        #expect(try stored(second, fixture.infoHashHex).v2 == Metainfo(torrentFile: fixture.metainfo).v2)
    }

    private func stored(isStored folder: TemporaryDirectory, _ hash: String) throws -> Metainfo {
        try Metainfo(torrentFile: try #require(TorrentFiles(paths: folder.paths).loadMetainfo(InfoHash(v1: Digest20(hex: hash)!))), isStored: true)
    }

    @Test(arguments: [TorrentFixture.Version.v2, .hybrid]) func resumeAndCheckFiles(_ version: TorrentFixture.Version) async throws {
        let fixture = TorrentFixture.version2("again", Self.files, version, trackers: [["http://127.0.0.1:9/a"]])
        let seeder = try TestClient()
        let seeding = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        var job = try await leecher.job(fixture)
        job.speedLimit = 1 << 20
        let first = EventLog(leecher.client.start(job, resume: false))
        await eventually { (first.progress.last?.received ?? 0) > mebibyte }
        await leecher.client.pause(job.id)
        await eventually { first.isOver }
        let kept = try #require(first.paused?.receivedBytes)
        #expect(kept > 0 && kept < fixture.contentLength)

        // With the record, nothing verified is fetched again.
        // The record names the seeder too, so this one cannot call anybody.
        let quiet = try TestClient(folder: leecher.folder) { $0.torrentUTPEnabled = false } environment: {
            $0.tracker = FakeTracker.peers { [] }
            $0.connector = NoTCP()
        }
        job.speedLimit = nil
        let second = EventLog(quiet.client.start(job, resume: true))
        guard await eventually({ second.progress.last?.received == kept || second.isOver }), !second.isOver else {
            Issue.record("Kept \(kept), then \(second.events)")
            return
        }
        // Checked again after damage: that piece is missing, the others are not.
        let session = try #require(quiet.client.session(job.id))
        let geometry = try #require(await session.content?.geometry)
        let piece = try #require(await session.content?.picker.verified.indexes.first)
        let file = try #require(geometry.spans(offset: geometry.offset(of: piece), length: 1).first)
        let path = geometry.files[file.file].path.reduce(quiet.downloads.appending(path: "again.macdmpart")) { $0.appending(path: $1) }
        let handle = try FileHandle(forUpdating: path)
        try handle.seek(toOffset: UInt64(file.fileOffset))
        let byte = try #require(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: UInt64(file.fileOffset))
        try handle.write(contentsOf: Data([byte ^ 1]))
        try handle.close()
        await quiet.client.recheck(job.id)
        await eventually { second.progress.last?.received == kept - Int64(geometry.size(of: piece)) }
        await quiet.client.pause(job.id)

        // Without the record, the files are checked.
        let state = try #require(job.torrent)
        TorrentFiles(paths: leecher.folder.paths).deleteResume(try #require(InfoHash(state)))
        let before = await seeder.client.torrentSnapshot(seeding.job.id)?.uploadedBytes ?? 0
        let last = try TestClient(folder: leecher.folder) { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let finished = try #require(await EventLog(last.client.start(job, resume: true)).finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        let after = await seeder.client.torrentSnapshot(seeding.job.id)?.uploadedBytes ?? 0
        #expect(after - before == fixture.contentLength - kept + Int64(geometry.size(of: piece)))
        await last.client.shutDown()
        await quiet.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T7_unwantedFilesOfAVersion2TorrentAreNotFetched() async throws {
        let fixture = TorrentFixture.version2("part", Self.files, .hybrid, trackers: [["http://127.0.0.1:9/a"]])
        let peer = try await ScriptedSeeder.start(fixture, hashes: Self.answer(fixture), answer: Self.bytes(fixture))
        let port = peer.port
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await leecher.job(fixture)
        let order = try #require(job.torrent?.files.map(\.path))
        let wanted = try await leecher.job(fixture) { job in for index in order.indices where order[index] != ["sub", "small"] { job.torrent?.files[index].wanted = false } }
        let finished = try #require(await EventLog(leecher.client.start(wanted, resume: false)).finish())
        #expect(finished.bytes == 77 && peer.served == 1)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: finished.partPath).sorted() == ["sub", "sub/small"])
        await leecher.client.shutDown()
    }

    @Test func hashRequestsAreServedInBounds() async throws {
        let fixture = TorrentFixture.version2("serve.bin", [.init(["serve.bin"], size: 700 * 16_384)], pieceLength: 32_768)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let tree = TestMerkleTree(fixture.files[0].content)
        let peer = ScriptedPeer.connect(toPort: try #require(seeder.client.portStatus.listening))
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-abcdefghijkl"))
        _ = try await peer.receive(exactly: 68)
        func ask(_ layer: Int, _ index: Int, _ length: Int, _ proof: Int, root: Data? = nil) async throws -> (id: UInt8, payload: Data) {
            let question = (root ?? tree.root) + [layer, index, length, proof].reduce(Data()) { $0 + ScriptedPeer.word(UInt32($1)) }
            try await peer.send(ScriptedPeer.frame(21, question))
            while true {
                guard let message = try await peer.receiveMessage(), [21, 22, 23].contains(message.id) else { continue }
                #expect(message.payload.prefix(48) == question)
                return (message.id, Data(message.payload.dropFirst(48)))
            }
        }
        // While choked, as the protocol wants.
        for (layer, index, length, proof) in [(1, 0, 256, 8), (1, 256, 256, 8), (0, 512, 512, 9), (0, 698, 2, 9), (0, 0, 2, 0)] {
            let answer = try await ask(layer, index, length, proof)
            #expect(answer.id == 22 && answer.payload == tree.answer(layer: layer, index: index, length: length, proofLayers: proof), "\(layer) \(index)")
        }
        // Too many at once, odd numbers, outside the tree, another file.
        for (layer, index, length, proof) in [(0, 0, 1_024, 0), (0, 0, 3, 0), (0, 1, 2, 0), (0, 0, 1, 0), (0, 1_024, 2, 0), (10, 0, 2, 0), (0, 0, 2, 10), (0, 0, 2, 0xFFFF)] {
            #expect(try await ask(layer, index, length, proof).id == 23, "\(layer) \(index) \(length)")
        }
        #expect(try await ask(0, 0, 2, 0, root: Data(count: 32)).id == 23)
        // A peer that never stops asking is not served for ever.
        var rejected = false
        for _ in 0..<40 where !rejected { rejected = try await ask(0, 0, 512, 0).id == 23 }
        #expect(rejected)
        // Hashes nobody asked for, with the wrong size, end the connection.
        try await peer.send(ScriptedPeer.frame(22, tree.root + ScriptedPeer.word(0) + ScriptedPeer.word(0) + ScriptedPeer.word(4) + ScriptedPeer.word(0) + Data(count: 32)))
        #expect(await peer.waitForClose(within: .seconds(30)))
        await seeder.client.shutDown()
    }

    @Test func aMagnetWithHashesOfTwoTorrentsFails() async throws {
        // The peer has a version 1 torrent. One with both hashes would refuse the connection.
        let fixture = TorrentFixture.single("two.bin", size: 100_000)
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let job = try await magnetJob(leecher, "magnet:?xt=urn:btih:\(fixture.infoHashHex)&xt=urn:btmh:1220\(String(repeating: "ab", count: 32))&x.pe=127.0.0.1:\(port)")
        let log = EventLog(leecher.client.start(job, resume: false))
        await eventually { log.isOver }
        #expect(log.failure == .hybridMismatch)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func oneHybridAddedByBothItsHashesRunsOnce() async throws {
        let tracker = try await TorrentTracker.start()
        let fixture = TorrentFixture.version2("once.bin", [.init(["once.bin"], size: 4 * mebibyte)], .hybrid, trackers: [[tracker.httpURL]])
        let seeder = try TestClient()
        try await seeder.seed(fixture)
        let leecher = try TestClient()
        var first = try await magnetJob(leecher, "magnet:?xt=urn:btih:\(fixture.infoHashHex)&tr=\(tracker.httpURL)")
        first.speedLimit = 256 * 1024
        let log = EventLog(leecher.client.start(first, resume: false))
        await eventually { log.lastState?.metadataComplete == true }
        // Known by now, so that the second is refused at once.
        let second = EventLog(leecher.client.start(try await magnetJob(leecher, "magnet:?xt=urn:btmh:1220\(fixture.infoHashV2Hex)"), resume: false))
        await eventually { second.isOver }
        #expect(second.failure == .jobAlreadyRunning && !log.isOver)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }
}
